"""Takes the rendered chart apart for scripts/test-setup.sh, so the test runs what the cluster would run.

Writes into OUT_DIR:
  setup/        the files of the ConfigMap postgres-setup (roles.conf and the scripts), as the Pods mount them
  image         the server image, by digest
  server-args   the server's arguments, one per line
  server.env    the server container's environment (POSTGRES_USER, POSTGRES_PASSWORD_FILE, POSTGRES_INITDB_ARGS)
  client.env    the setup Job's environment without PGHOST, which the test points at its own server
  backup.env    the same of the backup's CronJob, without BACKUP_DIR too
  prestop       the server's preStop command, one word per line

Needs PyYAML (GitHub's Ubuntu runners have it). Usage: python3 scripts/extract_render.py RENDER.yaml OUT_DIR
"""

import sys
from pathlib import Path

import yaml


def only(docs, kind, name_suffix=""):
    found = [d for d in docs if d["kind"] == kind and d["metadata"]["name"].endswith(name_suffix)]
    if len(found) != 1:
        sys.exit(f"expected one {kind} named *{name_suffix} in the render, found {len(found)}")
    return found[0]


def container_of(workload):
    return workload["spec"]["template"]["spec"]["containers"][0]


def env_file(container, leave_out=()):
    # One NAME=value per line, as docker run --env-file reads it (no quotes, the value runs to the end of the line).
    lines = [f"{e['name']}={e['value']}" for e in container.get("env", []) if "value" in e and e["name"] not in leave_out]
    return "\n".join(lines) + "\n"


def main(render_path: str, out_path: str) -> None:
    docs = [d for d in yaml.safe_load_all(Path(render_path).read_text()) if d]
    out = Path(out_path)

    setup = out / "setup"
    setup.mkdir(parents=True, exist_ok=True)
    for name, text in only(docs, "ConfigMap", "-setup")["data"].items():
        (setup / name).write_text(text)

    server = container_of(only(docs, "StatefulSet"))
    (out / "image").write_text(server["image"] + "\n")
    (out / "server-args").write_text("\n".join(server["args"]) + "\n")
    (out / "server.env").write_text(env_file(server))
    (out / "prestop").write_text("\n".join(server["lifecycle"]["preStop"]["exec"]["command"]) + "\n")

    job = container_of(only(docs, "Job", "-setup"))
    if job["image"] != server["image"]:
        sys.exit("the setup Job does not run the server's image")
    (out / "client.env").write_text(env_file(job, leave_out={"PGHOST"}))

    backup = container_of(only(docs, "CronJob", "-backup")["spec"]["jobTemplate"])
    (out / "backup.env").write_text(env_file(backup, leave_out={"PGHOST", "BACKUP_DIR"}))

    print(f"took {', '.join(sorted(p.name for p in setup.iterdir()))}, the image, {len(server['args'])} server arguments and the environments")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    main(sys.argv[1], sys.argv[2])
