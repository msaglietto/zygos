"""Harbor agent for one Zygos task command.

The adapter version is the `adapter_version` const in src/worker/trial.zig.
Harbor loads this class as `eval.harbor.zygos_agent:ZygosAgent`. Approved
model catalogs are keyless; credentials enter only the container exec env.

`ZYGOS_CONFIG` names a host `zygos.zon`; it is uploaded next to the binary
and passed as `--config`, so a configuration arm differs from its control
only in that file. The route table must name the keyless catalog's slug,
`zygos::providers::deepseek-flash` for the DeepSeek catalog below.

`ZYGOS_MODE=mission` runs the task through the mission loop instead:
the instruction becomes a brief, `zygos mission start` runs in the task
workspace with the uploaded `zygos.zon` as its route table (which model does
each of the four steps), the completion gate parks after one second because
no console answers it, and Harbor's verifier judges the workspace. The
planning root lives under the agent log directory, outside the workspace.
Both approved catalog rows are uploaded (`deepseek-flash`, `glm-flash`) so a
route table may send steps to either; keys enter only through the exec env.

A `zygos.zon` may carry `.steps` (the mission pipeline). Each step's
`.definition` file is uploaded next to the uploaded `zygos.zon` at the same
relative path, so the path resolves inside the container, and
`mission-run.json` records the pipeline (id, definition path, definition
SHA-256, tools) for the report to check against the arm and the trace.
"""

from __future__ import annotations

import os
import shlex
import tempfile
from pathlib import Path

from harbor.agents.base import BaseAgent
from harbor.environments.base import BaseEnvironment
from harbor.models.agent.context import AgentContext
from harbor.models.trial.paths import EnvironmentPaths

def _adapter_version() -> str:
    root = Path(__file__).resolve().parents[2]
    text = (root / "src" / "worker" / "trial.zig").read_text(encoding="utf-8")
    marker = 'pub const adapter_version = "'
    for line in text.splitlines():
        stripped = line.strip()
        if stripped.startswith(marker) and stripped.endswith('";'):
            return stripped[len(marker) : -2]
    return "unknown"


ADAPTER_VERSION = _adapter_version()
DATASET = "terminal-bench/terminal-bench-2-1"
APPROVED_MODEL = "glm-5.3-flash"
TASK_COMMAND = (
    "zygos task run --offline --workspace <workspace> "
    "--out trial.json --events events.jsonl"
)
# The operator catalog row, without a key. The container reads this file.
PILOT_CATALOG = """[[providers]]
name = "GLM Flash"
type = "anthropic_compatible"
model = "glm-5.3-flash"
endpoint = "https://api.z.ai/api/anthropic"
key_env = "Z_AI_API_KEY"
max_tokens = 8192
"""

DEEPSEEK_MODEL = "deepseek/deepseek-v4.1-flash"
# Mission mode boots every row; the route table picks who does each step.
MISSION_CATALOG = """[[providers]]
name = "Deepseek Flash"
type = "openai_compatible"
model = "deepseek/deepseek-v4.1-flash"
endpoint = "https://openrouter.ai/api/v1"
key_env = "DEEPSEEK_API_KEY"
max_tokens = 8192
temperature = 0.7

[[providers]]
name = "GLM Flash"
type = "anthropic_compatible"
model = "glm-5.3-flash"
endpoint = "https://api.z.ai/api/anthropic"
key_env = "Z_AI_API_KEY"
max_tokens = 8192
temperature = 0.7
"""
MISSION_KEY_ENVS = ("DEEPSEEK_API_KEY", "Z_AI_API_KEY")
# Files the adapter puts in the agent directory itself; a step definition may not shadow them.
MISSION_UPLOADED = ("zygos", "zygos.zon", "brief.md", "providers.toml")
MISSION_BUDGET_TOKENS = 1_000_000
DEEPSEEK_CATALOG = """[[providers]]
name = "Deepseek Flash"
type = "openai_compatible"
model = "deepseek/deepseek-v4.1-flash"
endpoint = "https://openrouter.ai/api/v1"
key_env = "DEEPSEEK_API_KEY"
max_tokens = 8192
temperature = 0.7
"""


def approved_config(model_name: str | None) -> tuple[str, str, str]:
    model = model_name or APPROVED_MODEL
    if model == APPROVED_MODEL:
        return model, PILOT_CATALOG, "Z_AI_API_KEY"
    if model == DEEPSEEK_MODEL:
        return model, DEEPSEEK_CATALOG, "DEEPSEEK_API_KEY"
    raise RuntimeError("refusing an unapproved live model")


def run_mode() -> str:
    mode = os.environ.get("ZYGOS_MODE", "task")
    if mode not in ("task", "mission"):
        raise RuntimeError("ZYGOS_MODE must be task or mission")
    return mode


def mission_brief(task_id: str, instruction: str, budget_tokens: int = MISSION_BUDGET_TOKENS) -> str:
    """A brief that passes the W1 lint, with the instruction as its objective.

    The objective section runs to the next level-2 heading, so it goes last
    and any level-2 heading inside the instruction is demoted one level;
    the model still sees the heading text.
    """
    body = "\n".join(
        ("#" + line) if line.startswith("## ") else line for line in instruction.splitlines()
    ).strip()
    return (
        "---\n"
        f"mission: {task_id}\n"
        "budget:\n"
        f"  max_tokens: {budget_tokens}\n"
        "gates:\n"
        "  external_actions: human\n"
        "---\n"
        "\n"
        f"# Mission: {task_id}\n"
        "\n"
        "## Success criteria\n"
        "\n"
        "| # | Criterion | Verified by |\n"
        "|---|-----------|-------------|\n"
        "| 1 | The objective below is satisfied in the workspace | Harbor verifier (hidden tests) |\n"
        "\n"
        "## Non-goals\n"
        "\n"
        "- Changes outside the workspace\n"
        "- Asking a human; no console answers this run\n"
        "\n"
        "## Objective\n"
        "\n"
        f"{body}\n"
    )


def terminal_reply(stdout: str) -> dict | None:
    """The mission CLI's terminal reply: the last `{"state":...}` object on
    stdout. It can share a line with the console gate prompt, which has no
    trailing newline, so the object is searched for inside each line."""
    import json

    for line in reversed(stdout.splitlines()):
        start = line.rfind('{"state"')
        if start < 0:
            continue
        try:
            value = json.loads(line[start:])
        except ValueError:
            continue
        if isinstance(value, dict):
            return value
    return None


class ZygosAgent(BaseAgent):
    def __init__(
        self,
        logs_dir: Path,
        model_name: str | None = None,
        agent_timeout_sec: float | None = None,
        **kwargs,
    ):
        super().__init__(logs_dir=logs_dir, model_name=model_name, **kwargs)
        self._agent_timeout_sec = agent_timeout_sec

    @staticmethod
    def name() -> str:
        return "zygos"

    def version(self) -> str:
        return ADAPTER_VERSION

    def dry_run(self) -> str:
        return (
            f"dataset: {DATASET}\n"
            f"command: {TASK_COMMAND}\n"
            f"adapter_version: {ADAPTER_VERSION}\n"
        )

    async def setup(self, environment: BaseEnvironment) -> None:
        _, catalog_text, _ = approved_config(self.model_name)
        if run_mode() == "mission":
            catalog_text = MISSION_CATALOG
        binary = os.environ.get("ZYGOS_LINUX_BIN", "")
        path = Path(binary)
        if not path.is_file():
            raise RuntimeError("ZYGOS_LINUX_BIN is not a file")
        env_paths = EnvironmentPaths.for_os(environment.os)
        target = str(env_paths.agent_dir / "zygos")
        await environment.upload_file(source_path=path, target_path=target)
        await environment.exec(
            command=f"chmod +x {shlex.quote(target)}",
            user="root",
        )
        catalog = Path(self.logs_dir) / "providers.toml"
        catalog.write_text(catalog_text, encoding="utf-8")
        await environment.upload_file(
            source_path=catalog,
            target_path=str(env_paths.agent_dir / "providers.toml"),
        )
        if environment.os == "linux":
            # Zig scans these system bundles; minimal task images may omit them.
            probe = await environment.exec(
                command=(
                    "for bundle in /etc/ssl/certs/ca-certificates.crt "
                    "/etc/pki/tls/certs/ca-bundle.crt /etc/ssl/ca-bundle.pem "
                    "/etc/pki/tls/cacert.pem "
                    "/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem "
                    '/etc/ssl/cert.pem; do if [ -s "$bundle" ]; then exit 0; fi; done; exit 1'
                ),
                user="root",
            )
            if probe.return_code not in (0, 1):
                raise RuntimeError("certificate probe failed")
            if probe.return_code == 1:
                source = Path(os.environ.get("ZYGOS_CA_BUNDLE", ""))
                if not source.is_file():
                    raise RuntimeError("ZYGOS_CA_BUNDLE must name a CA bundle")
                bundle = source.read_bytes()
                if b"-----BEGIN CERTIFICATE-----" not in bundle or b"-----END CERTIFICATE-----" not in bundle:
                    raise RuntimeError("ZYGOS_CA_BUNDLE is not a PEM CA bundle")
                directory = await environment.exec(
                    command="mkdir -p /etc/ssl/certs", user="root",
                )
                if directory.return_code != 0:
                    raise RuntimeError("certificate directory creation failed")
                await environment.upload_file(
                    source_path=source,
                    target_path="/etc/ssl/certs/ca-certificates.crt",
                )

    async def run(
        self,
        instruction: str,
        environment: BaseEnvironment,
        context: AgentContext,
    ) -> None:
        del context
        model, _, key_env = approved_config(self.model_name)
        key = os.environ.get(key_env)
        if not key:
            raise RuntimeError(f"{key_env} is not set")
        task_id = os.environ.get("ZYGOS_TASK_ID", "")
        if not task_id or "/" in task_id or ".." in task_id:
            raise RuntimeError("ZYGOS_TASK_ID is missing")
        step_cap = int(os.environ.get("ZYGOS_STEP_CAP", "24"))
        if step_cap < 1 or step_cap > 32:
            raise RuntimeError("step cap is outside 1..32")
        trim = os.environ.get("ZYGOS_TRIM", "on")
        if trim not in ("on", "off"):
            raise RuntimeError("trim must be on or off")
        workspace = os.environ.get("ZYGOS_WORKSPACE", "/app")
        if not workspace.startswith("/"):
            raise RuntimeError("ZYGOS_WORKSPACE is not absolute")
        config = os.environ.get("ZYGOS_CONFIG")
        if config is not None and not Path(config).is_file():
            raise RuntimeError("ZYGOS_CONFIG is not a file")
        mode = run_mode()
        if mode == "mission" and config is None:
            raise RuntimeError("ZYGOS_MODE=mission requires ZYGOS_CONFIG")

        env_paths = EnvironmentPaths.for_os(environment.os)
        timeout = 570
        if self._agent_timeout_sec:
            timeout = max(1, int(self._agent_timeout_sec) - 30)
        if mode == "mission":
            await self.run_mission(environment, env_paths, instruction, key_env, key, task_id, step_cap, workspace, Path(config), timeout)
            return
        instruction_path = env_paths.agent_dir / "instruction.txt"
        host_instruction = Path(self.logs_dir) / "instruction.txt"
        host_instruction.write_text(instruction, encoding="utf-8")
        await environment.upload_file(
            source_path=host_instruction,
            target_path=str(instruction_path),
        )

        binary = str(env_paths.agent_dir / "zygos")
        trial_path = str(env_paths.agent_dir / "trial.json")
        events_path = str(env_paths.agent_dir / "events.jsonl")
        parts = [
            binary,
            "task",
            "run",
            "--model",
            model,
            "--workspace",
            workspace,
            "--out",
            trial_path,
            "--events",
            events_path,
            "--step-cap",
            str(step_cap),
            "--task-id",
            task_id,
            "--dataset",
            DATASET,
            "--instruction-file",
            str(instruction_path),
            "--trim",
            trim,
        ]
        if config is not None:
            config_path = env_paths.agent_dir / "zygos.zon"
            # The uploaded bytes are kept with the logs: the trial pins
            # their SHA-256 and a report must be able to show the file.
            host_config = Path(self.logs_dir) / "zygos.zon"
            host_config.write_bytes(Path(config).read_bytes())
            await environment.upload_file(
                source_path=host_config,
                target_path=str(config_path),
            )
            parts += ["--config", str(config_path)]
        # The turn's wall clock sits under the exec ceiling so the trial is
        # written before Harbor kills the command.
        parts += ["--timeout-ms", str(max(1000, (timeout - 30) * 1000))]
        command = " ".join(shlex.quote(part) for part in parts)
        # The key stays in the exec env. It is not part of the command.
        result = await environment.exec(
            command=command,
            env={
                key_env: key,
                "AI_PROVIDERS_CONFIG": str(env_paths.agent_dir / "providers.toml"),
            },
            timeout_sec=timeout,
        )
        for stream in ("stdout", "stderr"):
            text = getattr(result, stream, "") or ""
            (Path(self.logs_dir) / f"{stream}.txt").write_text(
                text.replace(key, "[REDACTED]"),
                encoding="utf-8",
            )
        if not environment.capabilities.mounted:
            try:
                await environment.download_file(
                    source_path=trial_path,
                    target_path=Path(self.logs_dir) / "trial.json",
                )
            except Exception as exc:
                self.logger.error("failed to download trial.json: %s", exc)
        if result.return_code != 0:
            (Path(self.logs_dir) / "exit-code.txt").write_text(
                str(result.return_code), encoding="utf-8"
            )

    async def run_mission(
        self,
        environment: BaseEnvironment,
        env_paths: EnvironmentPaths,
        instruction: str,
        key_env: str,
        key: str,
        task_id: str,
        step_cap: int,
        workspace: str,
        config: Path,
        timeout: int,
    ) -> None:
        import hashlib
        import json

        from eval.campaign import read_config

        logs = Path(self.logs_dir)
        agent_dir = env_paths.agent_dir
        brief_text = mission_brief(task_id, instruction)
        (logs / "brief.md").write_text(brief_text, encoding="utf-8")
        await environment.upload_file(source_path=logs / "brief.md", target_path=str(agent_dir / "brief.md"))
        (logs / "zygos.zon").write_bytes(config.read_bytes())
        await environment.upload_file(source_path=logs / "zygos.zon", target_path=str(agent_dir / "zygos.zon"))
        # The pipeline is read once, from the same files that are uploaded.
        # A `.definition` resolves relative to the .zon's directory, so each
        # file lands next to the uploaded zygos.zon at the same relative path.
        pipeline, loops = read_config(config)
        made: set[str] = set()
        for step in pipeline:
            relative = step["definition"]
            if relative is None:
                continue
            target = agent_dir / relative
            parent = str(target.parent)
            if parent not in made and parent != str(agent_dir):
                made.add(parent)
                prepared = await environment.exec(command=f"mkdir -p {shlex.quote(parent)}")
                if prepared.return_code != 0:
                    raise RuntimeError(f"could not create {parent} for step definition {relative}")
            if relative in MISSION_UPLOADED or relative.split("/")[0] == "planning":
                raise RuntimeError(f"step definition {relative} would overwrite a file the adapter owns")
            data = (config.resolve().parent / relative).read_bytes()
            if hashlib.sha256(data).hexdigest() != step["definition_sha256"]:
                raise RuntimeError(f"step definition {relative} changed while the run was starting")
            staged = logs / relative
            staged.parent.mkdir(parents=True, exist_ok=True)
            staged.write_bytes(data)
            await environment.upload_file(source_path=staged, target_path=str(target))
        planning = agent_dir / "planning"
        binary = str(agent_dir / "zygos")
        command = " && ".join([
            f"cd {shlex.quote(workspace)}",
            " ".join(shlex.quote(p) for p in (
                binary, "mission", "start", str(agent_dir / "brief.md"), "--planning", str(planning), "--no-tui",
            )),
        ])
        # Every approved key that the host holds rides along: the route
        # table may send a step to either catalog row.
        keys = {name: os.environ[name] for name in MISSION_KEY_ENVS if os.environ.get(name)}
        keys[key_env] = key
        env = dict(keys)
        env.update({
            "AI_PROVIDERS_CONFIG": str(agent_dir / "providers.toml"),
            "ZYGOS_CONFIG": str(agent_dir / "zygos.zon"),
            "ZYGOS_NO_TUI": "1",
            # No console answers the completion gate: park quickly, the
            # verifier judges the workspace.
            "ZYGOS_APPROVAL_TIMEOUT_MS": "1000",
            "ZYGOS_ROLE_MAX_STEPS": str(step_cap),
            # The mission deadline sits under the exec ceiling so the process
            # returns and its trace survives.
            "ZYGOS_MISSION_TIMEOUT_MS": str(max(1000, (timeout - 45) * 1000)),
        })
        result = await environment.exec(command=command, env=env, timeout_sec=timeout)
        secrets = [v for v in keys.values() if v]
        for stream in ("stdout", "stderr"):
            text = getattr(result, stream, "") or ""
            for secret in secrets:
                text = text.replace(secret, "[REDACTED]")
            (logs / f"{stream}.txt").write_text(text, encoding="utf-8")
        reply = terminal_reply((logs / "stdout.txt").read_text(encoding="utf-8"))
        if reply is None:
            # The process ended without the terminal line (deadline, kill):
            # the trace under planning/ still carries usage. Recorded, not lost.
            reply = {"state": "lost", "stop": "no_terminal_reply", "exit_code": result.return_code}
        (logs / "mission.json").write_text(json.dumps(reply, indent=2) + "\n", encoding="utf-8")
        (logs / "mission-run.json").write_text(json.dumps({
            "mode": "mission",
            "task_id": task_id,
            "config_sha256": hashlib.sha256(config.read_bytes()).hexdigest(),
            "brief_sha256": hashlib.sha256(brief_text.encode("utf-8")).hexdigest(),
            "pipeline": [
                {k: s[k] for k in ("id", "definition", "definition_sha256", "tools")} for s in pipeline
            ],
            **({"loops": loops} if loops else {}),
            "role_max_steps": step_cap,
            "exec_timeout_sec": timeout,
            "exit_code": result.return_code,
        }, indent=2) + "\n", encoding="utf-8")
        if not environment.capabilities.mounted:
            try:
                await environment.download_dir(source_dir=str(planning), target_dir=logs / "planning")
            except Exception as exc:
                self.logger.error("failed to download planning/: %s", exc)
        if result.return_code != 0:
            (logs / "exit-code.txt").write_text(str(result.return_code), encoding="utf-8")
