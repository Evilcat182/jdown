"""Read and update the stack's .env file (mounted into jbot at /stack/.env).

Writes happen in place (same inode): .env is bind-mounted as a single file,
and replacing it with a new file would leave the mount pointing at the old one.
"""
import re

_LINE = re.compile(r"^\s*([A-Za-z_][A-Za-z0-9_]*)=(.*)$")


def _unquote(value: str) -> str:
    value = value.strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":
        return value[1:-1]
    return value


def read(path: str) -> dict[str, str] | None:
    """KEY -> value of the .env file, or None if it can't be read."""
    try:
        with open(path, encoding="utf-8") as f:
            lines = f.read().splitlines()
    except OSError:
        return None
    data = {}
    for line in lines:
        m = _LINE.match(line)
        if m:
            data[m.group(1)] = _unquote(m.group(2))
    return data


def validate(value: str) -> None:
    if "'" in value or "\n" in value or "\r" in value:
        raise ValueError("values in .env cannot contain a single quote (') or line breaks")


def write(path: str, updates: dict[str, str]) -> None:
    """Set KEY=value for each update, keeping comments and order. Raises OSError
    if the file can't be written and ValueError for values .env can't hold."""
    for value in updates.values():
        validate(value)
    with open(path, "r+", encoding="utf-8") as f:
        lines = f.read().splitlines()
        seen = set()
        for i, line in enumerate(lines):
            m = _LINE.match(line)
            if m and m.group(1) in updates:
                key = m.group(1)
                lines[i] = f"{key}='{updates[key]}'"
                seen.add(key)
        lines += [f"{key}='{value}'" for key, value in updates.items() if key not in seen]
        f.seek(0)
        f.write("\n".join(lines) + "\n")
        f.truncate()
