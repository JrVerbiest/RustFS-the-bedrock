# What each file does

A tour of this repository: what every file is for, and when you would change it.
To set up and use the store, read the [guide](guide.md) instead.

In daily use you edit only two files. They are yours, exist only on your
computer and are marked with `*` here:

```text
Makefile                      the commands you type
compose.yaml                  the containers behind those commands
.env.example                  template for .env
.env *                        your passwords and settings

bootstrap/                    sets up the store; runs in a container
  bootstrap.sh                creates the buckets, keys and access rules
  buckets.conf.example        template for buckets.conf
  buckets.conf *              the list of your data products
  policies/producer.json      what a producer key may do
  policies/consumer.json      what a consumer key may do

tests/                        checks the store; runs in a container
  smoke.sh                    tries what each key may and may not do

scripts/                      tools that start on your own computer
  generate_secrets.py         fills .env with random passwords
  delete_objects.sh           empties or removes a bucket

docs/                         what you are reading
  guide.md                    how to use the store
  files.md                    this page

README.md                     introduction, limitations and quick start
pyproject.toml, uv.lock       settings for the Python tools
LICENSE                       the MIT license
.gitignore                    what stays out of Git
```

## Commands and containers

### [Makefile](../Makefile)

Defines every `make` command; `make help` lists them. It also creates `.env` and
`buckets.conf` from their examples when they are missing. It ignores `RUSTFS_...`
variables that are already set in your terminal, so `.env` always decides.

Change it to add or alter a command.

### [compose.yaml](../compose.yaml)

Describes the three containers:

| Container | Started by | What it does |
| --- | --- | --- |
| `rustfs` | `make up` | The store. Runs until you stop it. |
| `bootstrap` | `make bootstrap`, `make shell`, `scripts/delete_objects.sh` | Does one job with the root login, then is removed. |
| `smoke` | `make test` | Runs the checks, then is removed. |

It also sets the ports, the volumes that hold the data and the logs, and the
versions of RustFS and `mc`, the command-line client the jobs use.

Change it to [upgrade RustFS](guide.md#upgrade-rustfs).

## Templates for your own settings

### [.env.example](../.env.example)

The template for `.env`, with an explanation of each setting. `make secrets`
copies it and fills in the passwords. This file is in Git, so never put a real
password in it.

### [bootstrap/buckets.conf.example](../bootstrap/buckets.conf.example)

The template for `bootstrap/buckets.conf`. It explains the format and declares
two example data products.

Change it only to give everyone a different example. Your own data products go
in `buckets.conf`.

## Creating buckets and keys

### [bootstrap/bootstrap.sh](../bootstrap/bootstrap.sh)

Makes the store match `buckets.conf`. `make bootstrap` runs it. In this order, it:

1. checks `buckets.conf` and the passwords in `.env`, and stops at the first
   mistake, before it changes anything;
2. creates each bucket, closes it to anyone without a key, and makes it keep old
   versions of files for the number of days you set;
3. creates the keys of each bucket and gives each key its access rules;
4. prints the [drift report](guide.md#what-the-drift-report-can-say): what is in
   the store but not in `buckets.conf`.

It never deletes a bucket, key or file, so it is safe to run again.

### [bootstrap/policies/](../bootstrap/policies)

The access rules, in the policy format that S3 uses. The bootstrap replaces
`__BUCKET__` with the name of a bucket, so a key works for that bucket only.

| File | What the key may do |
| --- | --- |
| [producer.json](../bootstrap/policies/producer.json) | List the bucket; read and write files in `internal/` and `external/`; cancel an upload that is not finished. Not delete. |
| [consumer.json](../bootstrap/policies/consumer.json) | List and read the current files in `external/`. Nothing else. |

A change applies to every data product after the next `make bootstrap`. Run
`make test` afterwards.

## Checks

### [tests/smoke.sh](../tests/smoke.sh)

Tries what each key may and may not do, for every data product in
`buckets.conf`. `make test` runs it. A line says `PASS` when an allowed action
works, or when a forbidden one is refused.

It runs against your real buckets. It writes small test files in
`internal/_smoke/` and `external/_smoke/`, and removes them again.

## Tools

### [scripts/generate_secrets.py](../scripts/generate_secrets.py)

Fills in `.env`. `make secrets` runs it. It reads `buckets.conf` to see which keys
are needed, adds the missing ones, and gives every empty password or key a random
value. It never changes a value that is already set, never prints a password, and
makes `.env` readable by you only.

### [scripts/delete_objects.sh](../scripts/delete_objects.sh)

Deletes all files in one bucket, and the bucket itself if you ask. It exists
because producer and consumer keys cannot delete. You run it directly, not
through `make`; see
[Delete files or bring them back](guide.md#7-delete-files-or-bring-them-back).

## Everything else

| File | Purpose |
| --- | --- |
| [README.md](../README.md) | The first page: what this is, its limitations, the quick start and the list of commands. |
| [docs/guide.md](guide.md) | How to set up the store, share data and solve problems. |
| [docs/files.md](files.md) | This page. |
| [pyproject.toml](../pyproject.toml) | The Python version, and the settings of Ruff, which checks the Python code. |
| [uv.lock](../uv.lock) | The exact version of Ruff. uv writes this file; do not edit it by hand. |
| [LICENSE](../LICENSE) | The MIT license: others may use, change and share this, if they keep the notice. |
| [.gitignore](../.gitignore) | The files Git skips, such as `.env`, `buckets.conf` and backups. |

## Files that exist only on your computer

Git ignores these, so a new clone does not have them.

| File | Made by | Holds |
| --- | --- | --- |
| `.env` | `make secrets` | Every password and key, including the root login. Never share it. |
| `bootstrap/buckets.conf` | `make secrets` | Your data products. No copy exists anywhere else, so [back it up](guide.md#back-up). |
| `.venv/`, `.ruff_cache/`, `scripts/__pycache__/` | uv, Ruff and Python | Temporary files. You can delete them. |
| `.luarc.json` | Quarto, if you use it | Editor settings. Nothing here reads it. |

The files in your buckets are not in this folder. They are in the Docker volume
`bedrock-rustfs-data`; the store's log is in `bedrock-rustfs-logs`.

## Which files a command uses

| Command | Runs | Reads |
| --- | --- | --- |
| `make secrets` | `scripts/generate_secrets.py` | `buckets.conf`; writes `.env` |
| `make up` | the `rustfs` container | `compose.yaml`, `.env` |
| `make bootstrap` | `bootstrap/bootstrap.sh` | `buckets.conf`, `.env`, `bootstrap/policies/` |
| `make test` | `tests/smoke.sh` | `buckets.conf`, `.env` |
| `make shell` | `mc` in the `bootstrap` container | `compose.yaml`, `.env` |
| `make lint` | Ruff and `bash -n` | `scripts/`, `bootstrap/bootstrap.sh`, `tests/smoke.sh` |

## What to change together

Some facts are written down in more than one file. If you change one, change the
others too:

| When you change | Also change |
| --- | --- |
| The rules for bucket or reader names in `bootstrap.sh` | `generate_secrets.py`, `smoke.sh`, `buckets.conf.example` and [part 4 of the guide](guide.md#4-add-a-data-product-or-a-reader) |
| Which keys a data product gets, in `bootstrap.sh` | `generate_secrets.py` and `smoke.sh` |
| What a key may do, in `bootstrap/policies/` | `smoke.sh`, `README.md` and [part 2 of the guide](guide.md#2-who-can-do-what) |
| The RustFS version in `compose.yaml` | The badge in `README.md` and [part 8 of the guide](guide.md#upgrade-rustfs) |
| The example data products in `buckets.conf.example` | `.env.example`, `README.md` and the examples in the guide |
| The comment at the top of `delete_objects.sh` | The line numbers in its `usage` function, which prints that comment as help |
| The list of shell scripts | `make lint` in the `Makefile`, which names each one |
| A title in the guide | The links to it in `README.md` and on this page, and the comments in `compose.yaml`, `.gitignore` and `bootstrap.sh` that name it |
