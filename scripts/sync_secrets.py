"""Create/overwrite a Modal secret from dotenv-formatted stdin.

Reads `op inject` output from a pipe so plaintext secrets never touch disk
(the modal CLI's --from-dotenv rejects process-substitution FIFOs).

Usage: op inject -i .env.tpl | uv run scripts/sync_secrets.py media-center
"""

import sys

import modal


def parse_dotenv(text: str) -> dict[str, str]:
    """Minimal KEY=VALUE parser (comments/blank lines skipped, matched quotes stripped)."""
    env = {}
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, _, value = line.partition("=")
        value = value.strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
            value = value[1:-1]
        env[key.strip()] = value
    return env


def split_secrets(env: dict[str, str]) -> tuple[dict, dict, dict]:
    required = {
        "SOMA_HUB_URL",
        "CAPTURE_SOMA_HUB_TOKEN",
        "CAPTURE_SOMA_AUTHORITY",
        "CAPTURE_GATEWAYS",
        "CAPTURE_WORKERS_AI_ACCOUNT_ID",
        "CAPTURE_WORKERS_AI_TOKEN",
        "CAPTURE_WORKERS_AI_MODEL",
    }
    if any(not env.get(field) for field in required):
        raise ValueError("Incomplete media capture runtime configuration")
    poller = {key: value for key, value in env.items() if not key.startswith("CAPTURE_")}
    capture = {key: env[key] for key in required}
    gateway = {"CAPTURE_GATEWAYS": capture["CAPTURE_GATEWAYS"]}
    return poller, capture, gateway


def main() -> None:
    if len(sys.argv) != 2:
        sys.exit(f"usage: <dotenv on stdin> | {sys.argv[0]} <secret-name>")
    env = parse_dotenv(sys.stdin.read())
    if not env:
        sys.exit("No secrets parsed from stdin")
    # Same call `modal secret create --force` makes (modal/cli/secret.py).
    poller, capture, gateway = split_secrets(env)
    name = sys.argv[1]
    for secret, keys in (
        (f"{name}-capture", capture),
        (f"{name}-capture-gateway", gateway),
        (name, poller),
    ):
        modal.Secret._create_deployed(secret, keys, overwrite=True)
        print(f"Synced {len(keys)} keys to Modal secret '{secret}'")


if __name__ == "__main__":
    main()
