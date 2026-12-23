#!/usr/bin/env python3
"""Fill the CHANGE_ME placeholders in ``.env`` with strong random credentials.

Why a script and not ``openssl rand`` in the README: credentials a human types
are credentials a human reuses. This module generates one distinct value per
placeholder and refuses to touch a line that already holds a real value, so it
is safe to re-run.

It also reads ``bootstrap/buckets.conf`` and appends any credential the declared
buckets need but ``.env`` does not yet have, so adding a bucket is two steps --
a line in ``buckets.conf``, then ``make secrets``.

Notes
-----
The file is rewritten in place with ``0600`` permissions. Nothing generated is
printed: a secret echoed into a scrollback buffer or a CI log is a leaked
secret.

Key rotation is a consequence of the "never overwrite a real value" rule rather
than a separate feature:

* Blank a ``*_SECRET`` and re-run -- the access key id is unchanged, so the
  bootstrap updates that user's secret in place.
* Blank both the ``*_KEY`` and the ``*_SECRET`` -- a new key id is generated,
  the bootstrap creates a *new* user, and the old one survives until it is
  removed by hand. The bootstrap's drift report names it on every run until
  then.

Examples
--------
Run through the Makefile, which is the supported entry point::

    make secrets

Or directly, against an explicit file::

    uv run python scripts/generate_secrets.py .env

See Also
--------
bootstrap/bootstrap.sh : Consumes these credentials, and is the authority on
    which roles each data product requires.
bootstrap/buckets.conf : Declares the data products whose credentials are generated.
"""

import os
import re
import secrets
import sys
from pathlib import Path

PLACEHOLDER = "CHANGE_ME"

# Access key IDs end up in logs, policy names and error messages, so they are
# readable; secrets are not.
KEY_CHARS = "abcdefghijklmnopqrstuvwxyz0123456789"

# RustFS refuses about a quarter of the key ids of exactly this length, with
# "access key is already in use": those that also read as 32 bytes in URL-safe
# base64. So no key id gets this length.
RESERVED_KEY_LENGTH = 43

# A data product bucket is dp-<data-product-name>. Must match the check in
# bootstrap/bootstrap.sh -- the bootstrap is the authority and reports the
# error properly, this only decides what to pre-generate.
BUCKET_NAME = re.compile(r"^dp-[a-z0-9]([a-z0-9-]{0,58}[a-z0-9])?$")

# The consumers column: comma-separated, each lowercase [a-z0-9_].
CONSUMER_NAMES = re.compile(r"^([a-z0-9_]+(,[a-z0-9_]+)*)?$")

# Every data product has a producer; each consumer named in buckets.conf adds a
# CONSUMER_<NAME> role. Must match roles_for() in bootstrap/bootstrap.sh.
PRODUCER_ROLE = "PRODUCER"


def new_key(var_name: str) -> str:
    """Build a readable but unguessable access key id from a variable name.

    The key id is an identifier, not a secret: it appears in bucket policies, in
    ``mc admin user list`` and in error messages, so it is derived from the
    variable name to stay greppable. The random suffix is what stops it being
    predictable from ``buckets.conf`` alone.

    Parameters
    ----------
    var_name : str
        The environment variable name the key is for, e.g.
        ``"DP_EXAMPLE_PRODUCER_KEY"``. A trailing ``"_KEY"`` is stripped;
        anything else is used as-is.

    Returns
    -------
    str
        The lower-cased stem followed by eight random characters from
        :data:`KEY_CHARS`, e.g. ``"dp_example_producer_k3f9x2qa"``. Nine when
        eight would make it :data:`RESERVED_KEY_LENGTH` long.

    See Also
    --------
    new_secret : Generates the matching secret access key.

    Examples
    --------
    >>> new_key("DP_EXAMPLE_PRODUCER_KEY")  # doctest: +SKIP
    'dp_example_producer_k3f9x2qa'
    """
    stem = var_name.removesuffix("_KEY").lower()
    size = 9 if len(f"{stem}_") + 8 == RESERVED_KEY_LENGTH else 8
    suffix = "".join(secrets.choice(KEY_CHARS) for _ in range(size))
    return f"{stem}_{suffix}"


def new_secret() -> str:
    """Generate one secret access key.

    Returns
    -------
    str
        A URL-safe base64 string of 43 characters, from 32 random bytes, that
        never starts with ``-``.

    Notes
    -----
    URL-safe so it survives ``.env`` parsing, shell quoting and S3 request
    signing without escaping, and comfortably over the 16-character minimum the
    bootstrap enforces.

    The secret is handed to ``mc`` as a positional argument, and one that starts
    with ``-`` would be read as a flag. About 1 in 64 raw values does, so those
    are discarded, which costs a fraction of a bit of entropy.

    See Also
    --------
    new_key : Generates the matching access key id.
    """
    while True:
        secret = secrets.token_urlsafe(32)
        if not secret.startswith("-"):
            return secret


def required_variables(buckets_conf: Path) -> list[str]:
    """List the credential variables the declared data products imply.

    Reads ``buckets.conf`` and expands each bucket into a producer and one
    consumer per name in its third column, so a data product declared there
    cannot be forgotten in ``.env``.

    Parameters
    ----------
    buckets_conf : Path
        Path to ``bootstrap/buckets.conf``. A missing file yields an empty list
        rather than an error, so the script still works on a checkout where only
        ``.env`` matters.

    Returns
    -------
    list of str
        Variable names in declaration order, ``_KEY`` before ``_SECRET`` for
        each role, e.g. ``["DP_EXAMPLE_PRODUCER_KEY",
        "DP_EXAMPLE_PRODUCER_SECRET", ...]``, each once. The caller filters
        against what ``.env`` already has.

    Notes
    -----
    A line the bootstrap would refuse (a name other than
    ``dp-<data-product-name>``, extra columns, or a consumer name that is
    malformed or listed twice) is skipped
    with a warning on stderr rather than raising: the bootstrap validates
    ``buckets.conf`` properly and reports the error, and this helper should not
    be the thing that fails first with a worse message. Nothing is written to
    ``.env`` for a skipped line.

    The optional third column of ``buckets.conf`` names the readers of the
    data product. Each becomes a ``CONSUMER_<NAME>`` role with a read-only key
    of its own, so one reader can be revoked without rotating the key every
    other reader shares. With no third column there is no consumer key at all.
    """
    if not buckets_conf.exists():
        return []
    wanted: list[str] = []
    for raw in buckets_conf.read_text().splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        fields = line.split()
        bucket = fields[0]
        consumers = fields[2] if len(fields) > 2 else ""
        names = consumers.split(",") if consumers else []
        if (
            not BUCKET_NAME.match(bucket)
            or len(fields) > 3
            or not CONSUMER_NAMES.match(consumers)
            or len(set(names)) != len(names)
        ):
            print(
                f"skipped {buckets_conf}: '{line}' is not 'dp-<data-product-name> <days> [consumers]'",
                file=sys.stderr,
            )
            continue
        prefix = bucket.replace("-", "_").upper()
        roles = [PRODUCER_ROLE, *(f"CONSUMER_{name.upper()}" for name in names)]
        for role in roles:
            wanted += [f"{prefix}_{role}_KEY", f"{prefix}_{role}_SECRET"]
    return list(dict.fromkeys(wanted))


def write_private(path: Path, text: str) -> None:
    """Replace a file in one step with one that only its owner can read.

    The text goes to a new ``0600`` file that then takes the old one's place, so
    a secret is never readable by others and a crash cannot leave half a file.

    Parameters
    ----------
    path : Path
        The file to replace. A symlink is followed, not overwritten.
    text : str
        The complete new content.
    """
    path = path.resolve()
    tmp = path.with_name(path.name + ".tmp")
    tmp.unlink(missing_ok=True)
    with os.fdopen(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as file:
        file.write(text)
    tmp.replace(path)


def main() -> int:
    """Fill an ``.env`` file with the credentials ``buckets.conf`` implies.

    Appends any missing variable, generates a value for every credential that is
    empty or still holds the :data:`PLACEHOLDER`, leaves every real value
    untouched, and restricts the file to ``0600``.

    Returns
    -------
    int
        ``0`` on success. ``1`` when the file contained nothing that looked like
        a credential, which almost always means the wrong file was passed.

    Raises
    ------
    SystemExit
        If the target file does not exist. ``make secrets`` copies
        ``.env.example`` into place first, so this only fires on a direct call.

    Notes
    -----
    A line counts as a credential when its name ends in ``_KEY``, ``_SECRET``,
    ``_USER`` or ``_PASSWORD``. Everything else -- ports, endpoints, log levels
    -- is copied through unchanged.

    Only the *names* of the variables touched are printed, never their values.

    The target file and the config file are taken from ``sys.argv``: the first
    argument is the ``.env`` to fill (default ``.env``), the second the
    ``buckets.conf`` to read (default ``bootstrap/buckets.conf`` beside it).
    """
    path = Path(sys.argv[1] if len(sys.argv) > 1 else ".env")
    if not path.exists():
        sys.exit(f"{path} does not exist. Run: cp .env.example .env")

    buckets_conf = (
        Path(sys.argv[2]) if len(sys.argv) > 2 else path.parent / "bootstrap/buckets.conf"
    )
    text = path.read_text()
    present = {
        line.split("=", 1)[0].strip()
        for line in text.splitlines()
        if "=" in line and not line.strip().startswith("#")
    }
    missing = [var for var in required_variables(buckets_conf) if var not in present]
    if missing:
        if not text.endswith("\n"):
            text += "\n"
        text += (
            "\n# Added automatically from bootstrap/buckets.conf. Local to this\n"
            "# deployment, like the buckets themselves; nothing to mirror.\n"
        )
        text += "".join(f"{var}={PLACEHOLDER}\n" for var in missing)

    out: list[str] = []
    filled: list[str] = []
    kept: list[str] = []

    for line in text.splitlines(keepends=True):
        stripped = line.strip()
        if not stripped or stripped.startswith("#") or "=" not in stripped:
            out.append(line)
            continue
        name, _, value = stripped.partition("=")
        name, value = name.strip(), value.strip()

        is_credential = name.endswith(("_KEY", "_SECRET", "_USER", "_PASSWORD"))
        if not is_credential:
            out.append(line)
            continue

        if PLACEHOLDER not in value and value:
            kept.append(name)
            out.append(line)
            continue

        generated = (
            new_key(name) if name.endswith("_KEY") or name.endswith("_USER") else new_secret()
        )
        out.append(f"{name}={generated}\n")
        filled.append(name)

    write_private(path, "".join(out))

    if missing:
        print(
            f"{len(missing)} credential(s) required by buckets.conf were missing and have been added."
        )
    print(f"{path}: {len(filled)} credential(s) generated, {len(kept)} left untouched.")
    if filled:
        print("  generated: " + ", ".join(filled))
    if kept:
        print("  kept (already set): " + ", ".join(kept))
    print(f"\nPermissions set to 0600. {path} is gitignored — keep it that way.")
    if not filled and not kept:
        print("\nNothing looked like a credential. Is this the right file?")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
