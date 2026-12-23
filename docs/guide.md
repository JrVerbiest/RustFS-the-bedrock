# Guide

How to set up the store, share a dataset, and run it day to day. Do part 1
first, from top to bottom. The other parts stand on their own: open one when you
need it.

> [!WARNING]
> Do not use this store in production. It is for local development and testing
> only. The [limitations](../README.md#limitations) say why.

1. [Set up your first data product](#1-set-up-your-first-data-product)
2. [Who can do what](#2-who-can-do-what)
3. [Connect a job or a reader](#3-connect-a-job-or-a-reader)
4. [Add a data product or a reader](#4-add-a-data-product-or-a-reader)
5. [Remove a data product or a reader](#5-remove-a-data-product-or-a-reader)
6. [Replace a password or key](#6-replace-a-password-or-key)
7. [Delete files or bring them back](#7-delete-files-or-bring-them-back)
8. [Back up, restore and upgrade](#8-back-up-restore-and-upgrade)
9. [Settings](#9-settings)
10. [When something goes wrong](#10-when-something-goes-wrong)

Run every command from the root of the repository, the folder with the
`Makefile`.

**Words used here**

| Word | Meaning |
| --- | --- |
| Data product | One dataset or group of datasets owned by a team. It gets one bucket, named `dp-<name>`. |
| Bucket | A top-level container for files in the store. |
| Producer | The job that writes a data product. |
| Consumer | A reader: someone or something that may read what a data product shares. |
| Key | A login for the store: a key id and a secret. |
| Policy | The access rules of a key. |
| Root | The administrator login. It can do everything. |
| `rc` and `mc` | Two programs that send commands to the store. You install `rc` on your computer. `mc` is ready for use in `make shell`, where you are root. |

## 1. Set up your first data product

You start with a ready-made example, `dp-example`. It has two readers,
`reporting` and `notebooks`. A second one, `dp-example-private`, has no readers.

You need:

- [Docker Desktop](https://docs.docker.com/desktop/setup/install), running;
- [uv](https://docs.astral.sh/uv/) and `make`;
- for step 3, `rc`, the RustFS command-line client: `brew install rustfs-cli`, or
  [another way to install it](https://github.com/rustfs/cli#installation).

### Step 1: create it

```bash
make secrets      # writes random passwords to .env, and the examples to buckets.conf
make up           # starts the store
make bootstrap    # creates the buckets and their keys
```

`make bootstrap` should report `none` under "Checking for drift".

### Step 2: check it

```bash
make test
```

This tries what each key may and may not do. Every line should say `PASS`, and
the last lines should say `0 failed`. A line such as `PASS  refused:  delete
internal/ object` means the store blocked the attempt, as it should.

### Step 3: write a file and read it back

Give `rc` two keys: one that writes and one that reads. It saves each under a
name, which you then put in front of a path. The parentheses keep the passwords
in `.env` out of the rest of your terminal session:

```bash
(
  . ./.env
  rc alias set example-producer  http://127.0.0.1:9000 "$DP_EXAMPLE_PRODUCER_KEY" "$DP_EXAMPLE_PRODUCER_SECRET"
  rc alias set example-reporting http://127.0.0.1:9000 "$DP_EXAMPLE_CONSUMER_REPORTING_KEY" "$DP_EXAMPLE_CONSUMER_REPORTING_SECRET"
)
```

Write as the producer, then read as the reader:

```bash
printf 'order_id,total\n1,9.50\n' > orders.csv
rc cp orders.csv example-producer/dp-example/external/orders/orders.csv   # shared
rc cp orders.csv example-producer/dp-example/internal/raw/orders.csv      # team only

rc cat example-reporting/dp-example/external/orders/orders.csv            # prints the file
rc ls  example-reporting/dp-example/internal/                             # AccessDenied
```

The last command is meant to fail: readers cannot see `internal/`.

You now have a working data product. From here you can:

- look at it in the console at <http://127.0.0.1:9001>. Log in with
  `RUSTFS_ROOT_USER` and `RUSTFS_ROOT_PASSWORD` from `.env`;
- [read it from DuckDB or Python](#3-connect-a-job-or-a-reader);
- [add your own data product](#4-add-a-data-product-or-a-reader).

The store keeps running until you stop it with `make down`. That keeps your
files, and `make up` starts it again.

## 2. Who can do what

Every bucket has two folders. Put what you share in `external/`, with one folder
per dataset, and everything else in `internal/`.

| Key | `internal/` | `external/` | Delete |
| --- | --- | --- | --- |
| Producer, one per data product | read and write | read and write | no |
| Consumer, one per reader | no access | read | no |
| Root | everything | everything | yes |

Each key works for its own data product only. Without a key, nothing is readable.

What a reader can open:

- **All of `external/`.** To share one dataset but not another with the same
  reader, make them two data products.
- **Nothing above it.** A reader has to start in `external/`. Listing the top of
  the bucket is refused.
- **Only the current version of a file.** Once you delete or replace a shared
  file, the store no longer gives readers the old one. A reader who already
  downloaded it still has that copy.
- **Files by name, not by version id.** A program that asks for a version id is
  refused, even when it is the current version. `mc cat` and `mc cp` do that for
  a single file; use `mc get` instead, or `rc`.

What happens to files:

- **Overwriting is safe.** The old version is kept for the number of days in
  `buckets.conf`. The producer can still read it, and root can
  [bring it back](#bring-files-back).
- **Current files never expire.**
- **An unfinished upload is discarded after 24 hours**, or sooner if the producer
  cancels it. Start it again if it was interrupted for longer.

## 3. Connect a job or a reader

Any program that can use S3 storage can use this store. Give each one only the
key made for it, and never the root login.

The keys are in `.env`. Their names follow the bucket and the role:

| Key | Names in `.env` |
| --- | --- |
| The producer of `dp-example` | `DP_EXAMPLE_PRODUCER_KEY`, `DP_EXAMPLE_PRODUCER_SECRET` |
| The reader `reporting` of `dp-example` | `DP_EXAMPLE_CONSUMER_REPORTING_KEY`, `DP_EXAMPLE_CONSUMER_REPORTING_SECRET` |

These are the settings a program can ask for:

| Setting | Value |
| --- | --- |
| Address, or endpoint | `http://127.0.0.1:9000` |
| The same, for a program that runs in a container | `http://host.docker.internal:9000` |
| Key id and secret | The values of `..._KEY` and `..._SECRET` in `.env` |
| URL style | `path` |
| SSL or TLS | Off |
| Region | Any, for example `us-east-1` |

### Read a file

These examples read the file from part 1. Fill in the key id and the secret of a
reader, and do not save them in a notebook or script that you share.

In DuckDB:

```sql
CREATE SECRET bedrock (
    TYPE s3,
    KEY_ID '<key id>',
    SECRET '<secret>',
    ENDPOINT '127.0.0.1:9000',
    URL_STYLE 'path',
    USE_SSL false
);

SELECT * FROM 's3://dp-example/external/orders/orders.csv';
```

In Python with pandas, which also needs the package `s3fs`:

```python
import pandas as pd

store = {
    "key": "<key id>",
    "secret": "<secret>",
    "endpoint_url": "http://127.0.0.1:9000",
}

orders = pd.read_csv("s3://dp-example/external/orders/orders.csv", storage_options=store)
```

### Write a file

This works the same way, with the key id and the secret of the producer. In
DuckDB:

```sql
COPY (SELECT 2 AS order_id, 3.25 AS total)
TO 's3://dp-example/external/orders/orders.parquet';
```

In pandas:

```python
orders.to_csv("s3://dp-example/external/orders/orders.csv", index=False, storage_options=store)
```

### Open a whole folder

A dataset can consist of several files in one folder. With a reader's key, some
programs can open such a folder at once and others cannot:

| Program | Whole folder | How |
| --- | --- | --- |
| DuckDB | yes | `SELECT * FROM 's3://dp-example/external/orders/*.parquet'` |
| Polars | yes | `pl.scan_parquet("s3://dp-example/external/orders/*.parquet", storage_options=...)` |
| pandas, PyArrow | **no** | Open the files one by one. The folder itself gives `Forbidden` or `ACCESS_DENIED`. |

## 4. Add a data product or a reader

`bootstrap/buckets.conf` lists every data product, one per line:

```text
dp-example            730   reporting,notebooks
dp-example-private    730
```

| Column | Example | Meaning |
| --- | --- | --- |
| Bucket | `dp-example` | `dp-` and a name in lowercase letters, digits and hyphens; 63 characters at most. It cannot be renamed later. |
| Days | `730` | How long to keep the old version of a file after it is overwritten or deleted. |
| Readers | `reporting,notebooks` | Optional. Lowercase letters, digits and `_`, separated by commas without spaces. |

1. Add a line for a new data product, or add a name to the last column for a new
   reader. Here, `dp-example` gets the reader `dashboard`, and `dp-example-new`
   is new:

   ```text
   dp-example            730   reporting,notebooks,dashboard
   dp-example-private    730
   dp-example-new        365   reporting
   ```

2. Apply and check it:

   ```bash
   make secrets && make bootstrap && make test
   ```

3. Give each new key to its job or reader, as in
   [part 3](#3-connect-a-job-or-a-reader).

The store keeps running, and existing files, passwords and keys stay as they are.
A reader gets a separate key for each data product, even under the same name.

## 5. Remove a data product or a reader

Taking a name out of `buckets.conf` does not remove anything from the store: its
key keeps working until you remove it too.

1. Delete the line, or the reader's name, from `bootstrap/buckets.conf`.
2. Run `make bootstrap`. The **drift report** lists in red what the store still
   has but `buckets.conf` does not:

   ```text
   undeclared key:     dp_example_consumer_notebooks_k3f9x2qa
   undeclared policy:  dp-example-consumer-notebooks
   ```

3. Open a shell with root access and remove what is listed. Remove keys before
   policies: a policy that a key still uses cannot be removed.

   ```bash
   make shell
   ```

   ```bash
   mc admin user remove bedrock dp_example_consumer_notebooks_k3f9x2qa
   mc admin policy remove bedrock dp-example-consumer-notebooks
   exit
   ```

4. If the report lists a bucket and you want its files gone for good, for
   example `dp-example-private`:

   ```bash
   scripts/delete_objects.sh dp-example-private --remove-bucket
   ```

5. Run `make bootstrap` again. The drift report should say `none`. You can then
   delete the matching lines from `.env`.

### What the drift report can say

Except for a bucket, run the command in `make shell`.

| Line | What it means | How to remove it |
| --- | --- | --- |
| `undeclared key` | This login is not in `buckets.conf`. It still works. | `mc admin user remove bedrock <key id>` |
| `undeclared policy` | These access rules are no longer needed. | `mc admin policy remove bedrock <policy>` |
| `undeclared bucket` | This bucket is not in `buckets.conf`. Its files are still there. | `scripts/delete_objects.sh <bucket> --remove-bucket` |
| `wrong access` | This key has other permissions than it should. | Take the extra policy away: `mc admin policy detach bedrock <policy> --user <key id>` |
| `extra access key` | Someone made another login, for example in the console. It works until you remove it. | `mc admin accesskey remove bedrock <key id>` |

## 6. Replace a password or key

### Change a secret

For example as routine:

1. In `.env`, empty the line but keep the name: `DP_EXAMPLE_PRODUCER_SECRET=`
2. Run `make secrets && make up && make bootstrap`.
3. Give the new secret to whoever uses it. The old one stops working at once.

This works for `RUSTFS_ROOT_PASSWORD` as well.

### Block a leaked key

Block it first:

```bash
make shell
```

```bash
mc admin user disable bedrock <key id>
exit
```

The key stays blocked, also after `make bootstrap`. Then empty both its `_KEY`
and `_SECRET` lines in `.env` and run `make secrets && make bootstrap` for a new
pair. The old key id now shows up in the drift report; remove it as in
[part 5](#5-remove-a-data-product-or-a-reader).

## 7. Delete files or bring them back

Only root can do this.

### Delete all files of a data product

There is a script for it, which asks you to type the bucket name first.

```bash
scripts/delete_objects.sh dp-example --dry-run         # show what would go; deletes nothing
scripts/delete_objects.sh dp-example                   # delete all files; you can still bring them back
scripts/delete_objects.sh dp-example --versions        # delete all files for good
scripts/delete_objects.sh dp-example --remove-bucket   # delete all files and the bucket for good
```

### Delete one file

In `make shell`:

```bash
mc rm bedrock/dp-example/external/orders/orders.csv                        # you can still bring it back
mc rm --versions --force bedrock/dp-example/external/orders/orders.csv     # gone for good
```

### Bring files back

A deleted or overwritten file is kept for the number of days in `buckets.conf`.
Until then you can bring it back in `make shell`.

A deleted file, or all deleted files of a data product:

```bash
mc undo --action DELETE bedrock/dp-example/external/orders/orders.csv
mc undo --action DELETE --recursive --force bedrock/dp-example/
```

The second command brings back every deleted file, also one that you deleted on
purpose before.

> [!CAUTION]
> Always include `--action DELETE`. Without it, `mc undo` also reverses an
> upload, and a file that was uploaded only once is then gone for good.

An overwritten file: list its versions, then copy the one you want over the
current one. The version id is the long code in the middle of each line.

```bash
mc ls --versions bedrock/dp-example/external/orders/orders.csv
mc cp --version-id <id> \
  bedrock/dp-example/external/orders/orders.csv \
  bedrock/dp-example/external/orders/orders.csv
```

### What deletes everything

These commands delete the data of **every** data product:

| Command | Asks first? |
| --- | --- |
| `make destroy` | Yes, type `DESTROY` |
| `docker compose down --volumes` | **No** |

`make down`, `make rebuild` and restarting Docker keep all data.

## 8. Back up, restore and upgrade

### Back up

```bash
make down
mkdir -p ~/bedrock-backup && chmod 700 ~/bedrock-backup     # only you can open it
docker compose run --rm -T --no-deps --entrypoint tar rustfs -C /data -cf - . > ~/bedrock-backup/data.tar
cp .env bootstrap/buckets.conf ~/bedrock-backup/
make up
```

The folder `bedrock-backup` holds all files, old versions and keys (`data.tar`),
the passwords (`.env`) and the list of data products (`buckets.conf`). Keep it
private, because the keys in it are readable text, and keep the three files
together. A new backup replaces the previous one.

### Restore

This replaces everything now in the store. In a new clone, first run
`cp -n ~/bedrock-backup/.env .env`.

```bash
make destroy &&
  cp ~/bedrock-backup/.env .env &&
  cp ~/bedrock-backup/buckets.conf bootstrap/buckets.conf &&
  docker compose run --rm -T --no-deps --entrypoint tar rustfs -C /data -xf - < ~/bedrock-backup/data.tar &&
  make up && make test
```

If you do not type `DESTROY`, or something goes wrong, it stops there and the
steps after it do not run.

### Upgrade RustFS

1. Read the [release notes](https://github.com/rustfs/rustfs/releases) and
   [security advisories](https://github.com/rustfs/rustfs/security/advisories).
2. Make a backup, as above.
3. In `compose.yaml`, find the line `image: rustfs/rustfs:1.1.0@sha256:...`.
   Change the version, and replace the code after `@` with the one this command
   prints for the new version. The code makes sure you always get that exact
   download.

   ```bash
   docker buildx imagetools inspect rustfs/rustfs:1.1.0 --format '{{.Manifest.Digest}}'
   ```

4. Run `make rebuild`. It downloads the new version, restarts the store and runs
   all checks.

To go back, put the old line back and restore the backup. Do not start an
old version on data that a newer one has used.

## 9. Settings

`make secrets` creates `.env` from `.env.example`. It fills in empty passwords
and keys and never changes one that is already set. Git ignores the file, and
only you can read it.

| Setting in `.env` | Default | Purpose |
| --- | --- | --- |
| `RUSTFS_BIND_ADDRESS` | `127.0.0.1` | Who can reach the store. The default means only this computer. |
| `RUSTFS_S3_PORT` | `9000` | Port for reading and writing. |
| `RUSTFS_CONSOLE_PORT` | `9001` | Port of the web console. |
| `RUSTFS_LOG_LEVEL` | `info` | `error`, `warn`, `info`, `debug` or `trace`. |
| `RUSTFS_CONSOLE_CORS` | `http://127.0.0.1:9001` | Web address the console is opened from. Change it together with the console port. |
| `RUSTFS_ENDPOINT_URL` | empty | A note for yourself: the address you give to jobs and readers. Nothing here reads it. |

After a change, run `make up`.

> [!WARNING]
> Keep `RUSTFS_BIND_ADDRESS` at `127.0.0.1`. The store uses plain HTTP, so on a
> network others could read your files as they are sent.

Without uv, run `cp .env.example .env` and then
`python3 scripts/generate_secrets.py .env` (Python 3.12 or newer).

## 10. When something goes wrong

`make status` shows whether the store is running. `make logs` shows what it is
doing; press Ctrl+C to leave. A line that starts with `ERROR:` says what is wrong
and what to do.

### With a `make` command

| What you see | What to do |
| --- | --- |
| `failed to connect to the docker API` or `Cannot connect to the Docker daemon` | Start Docker Desktop, wait until it is ready and try again. |
| `uv: No such file or directory` | Install [uv](https://docs.astral.sh/uv/). |
| `No .env found` or `RUSTFS_ROOT_USER is missing a value` | Run `make secrets`, then the command again. |
| `... is not set` from `make bootstrap` | Run `make secrets`, then `make bootstrap`. |
| `skipped bootstrap/buckets.conf: ...` from `make secrets` | That line has a mistake. `make bootstrap` tells you which. |
| `Ports are not available` or `port is already allocated` from `make up` | Another program uses the port. Set another `RUSTFS_S3_PORT` or `RUSTFS_CONSOLE_PORT` in `.env`. |
| `is disabled in the store; left disabled` from `make bootstrap` | Someone blocked this key. See [part 6](#6-replace-a-password-or-key), or allow it again in `make shell` with `mc admin user enable bedrock <key id>`. |
| `FAIL  log in with ...` from `make test` | Run `make bootstrap`, then `make test`. |
| `FAIL  refused: ... it SUCCEEDED` from `make test` | A key can do more than it should. Run `make bootstrap`, look for `wrong access` and [take it away](#what-the-drift-report-can-say). |
| `FAIL  no folder is public` from `make test` | Someone opened a folder to everyone. `make bootstrap` closes it. |
| `NOT deleted: another container uses the data` from `make destroy` | Remove the container that the command below that line shows, then run `make destroy` again. |
| `docker compose` ignores a change in `.env` | Your terminal has old values loaded, which win over `.env`. Open a new terminal, or use the `make` commands, which ignore them. |

### With a job or a reader

| What you see | What to do |
| --- | --- |
| `Could not connect` or `connection refused` | Run `make up`. A program that runs in a container needs [another address](#3-connect-a-job-or-a-reader). |
| `Could not resolve hostname` with the bucket name in front of `127.0.0.1` | Set the URL style to `path`. |
| `SSL connect error` | Turn SSL off, or start the address with `http://`. |
| `SignatureDoesNotMatch` | The secret is wrong. Copy it from `.env` again. |
| `InvalidAccessKeyId` | The key id is wrong, or the key was removed or blocked. |
| `Forbidden` or `ACCESS_DENIED` on a folder, in pandas or PyArrow | These cannot [open a whole folder](#open-a-whole-folder) with a reader's key. |
| `Access Denied` from `mc cat` or `mc cp` with a reader's key | Use `mc get`, or `rc`. See [part 2](#2-who-can-do-what). |
| Any other `AccessDenied` or `Forbidden` | The key may not do this. To see what was refused, use the command below. |

Try again, and run this within a minute. It shows the last request that was
refused: the action, the bucket, the file (`object`) and the key id (`account`).

```bash
docker compose logs --since 1m rustfs | grep 'request denied' | tail -1 |
  grep -oE '"(action|bucket|object|account)":"[^"]*"'
```

If it shows nothing, the key id or the secret is wrong. If the account is
`<anonymous>`, the program did not send a key at all.
