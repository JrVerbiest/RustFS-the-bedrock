# RustFS — the bedrock

[![Status: work in progress](https://img.shields.io/badge/status-work%20in%20progress-yellow.svg)](#rustfs--the-bedrock)
[![RustFS](https://img.shields.io/badge/RustFS-1.1.0-orange.svg)](https://rustfs.com)
[![Docker Compose](https://img.shields.io/badge/orchestration-Docker%20Compose-2496ED.svg)](https://docs.docker.com/compose/)
[![uv](https://img.shields.io/badge/managed%20with-uv-de5fe9.svg)](https://docs.astral.sh/uv/)
[![Ruff](https://img.shields.io/badge/lint-ruff-red.svg)](https://docs.astral.sh/ruff/)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

A local, S3-compatible object store ([RustFS](https://rustfs.com)) in Docker, for
building and testing data products on your own computer. Each data product gets
its own bucket, one key that can write to it, and a read-only key for every
reader you name.

> [!WARNING]
> **Do not use this store in production.** It is made for local development and
> testing on one computer, and for nothing else.
>
> Never put production data in it, and never keep the only copy of a file here.
> If the disk fails, everything in the store is lost.

## Limitations

This is why it cannot be used in a production setting:

| Limitation | What it means |
| --- | --- |
| One server, one disk | There is no second copy of your files, and no other server takes over when this one stops. |
| No automatic backups | You [make them yourself](docs/guide.md#back-up), and the store is off while you do. |
| No encryption | Files are sent over plain HTTP and stored unencrypted on your disk. |
| Passwords in a text file | Whoever can open `.env` can read, change and delete everything. |
| Keys never expire | A key works until you replace or remove it yourself. |
| No record of who did what | The log shows refused requests, but not who read or changed a file. |
| No storage limit | Nothing stops a data product from filling your disk. Old versions of files take up space too. |

And this is good to know when you develop with it:

| Limitation | What it means |
| --- | --- |
| This computer only | Programs on other computers cannot connect. |
| All or nothing for a reader | A reader can open everything that a data product shares. To hide one dataset from a reader, put it in a data product of its own. |
| Not every tool opens a whole folder | With a reader's key, pandas and PyArrow open one file at a time. DuckDB and Polars [can open a folder](docs/guide.md#open-a-whole-folder). |
| Tested on macOS only | It may also work on Linux or Windows, but that has not been tested. |

## Quick start

You need [Docker Desktop](https://docs.docker.com/desktop/setup/install)
(running), [uv](https://docs.astral.sh/uv/) and `make`.

```bash
git clone https://github.com/JrVerbiest/RustFS-the-bedrock.git
cd RustFS-the-bedrock

make secrets      # create .env with random passwords
make up           # start the store
make bootstrap    # create the buckets and keys
make test         # check the access rules; ends with "0 failed"
```

You now have two example data products, `dp-example` and `dp-example-private`.
The store is at these addresses, which only your own computer can reach:

| | Address | Log in with |
| --- | --- | --- |
| Files (S3 API) | `http://127.0.0.1:9000` | a producer or consumer key from `.env` |
| Web console | `http://127.0.0.1:9001` | `RUSTFS_ROOT_USER` and `RUSTFS_ROOT_PASSWORD` from `.env` |

Next, [store a first file](docs/guide.md#step-3-write-a-file-and-read-it-back) or
[add your own data product](docs/guide.md#4-add-a-data-product-or-a-reader).
To stop the store, run `make down`; your files are kept.

## How it works

You list your data products in `bootstrap/buckets.conf`, one per line:

```text
dp-example            730   reporting,notebooks
```

From this line, `make bootstrap` creates the bucket `dp-example` and three keys:
one for the producer, which is the job that writes, and one for each of the two
readers, called consumers. Old versions of its files are kept for 730 days.

Every bucket has two folders:

| Folder | Holds | Producer key | Consumer keys |
| --- | --- | --- | --- |
| `internal/` | The team's own data | read and write | no access |
| `external/<dataset>/` | What the team shares | read and write | read only |

None of these keys can delete a file. Only the root login, the administrator, can.

## Commands

| Command | What it does |
| --- | --- |
| `make help` | List all `make` commands |
| `make secrets` | Create or complete `.env`; never changes a password that is already set |
| `make up` / `make down` | Start / stop the store; data is kept |
| `make bootstrap` | Create what `buckets.conf` lists and report anything that does not match; safe to repeat |
| `make test` | Try what each key may and may not do |
| `make status` / `make logs` / `make console` | Show what is running / follow the logs / print the console address |
| `make shell` | Open a shell with `mc`, the command-line client, logged in as root |
| `make rebuild` | Download the versions in `compose.yaml`, restart, bootstrap and test; data is kept |
| `make lint` | Check the scripts for mistakes |
| `scripts/delete_objects.sh <bucket>` | **Delete all files of one data product**, after you type its name |
| `make destroy` | **Delete all data**, after you type `DESTROY` |

## Documentation

| I want to | Read |
| --- | --- |
| Set it up and store a first file | [Guide, part 1](docs/guide.md#1-set-up-your-first-data-product) |
| Know who can do what | [Guide, part 2](docs/guide.md#2-who-can-do-what) |
| Use the data in Python, DuckDB or another program | [Guide, part 3](docs/guide.md#3-connect-a-job-or-a-reader) |
| Add a data product or a reader | [Guide, part 4](docs/guide.md#4-add-a-data-product-or-a-reader) |
| Remove a data product or a reader | [Guide, part 5](docs/guide.md#5-remove-a-data-product-or-a-reader) |
| Replace a password, or block a leaked key | [Guide, part 6](docs/guide.md#6-replace-a-password-or-key) |
| Delete files, or bring them back | [Guide, part 7](docs/guide.md#7-delete-files-or-bring-them-back) |
| Back up, restore or upgrade | [Guide, part 8](docs/guide.md#8-back-up-restore-and-upgrade) |
| Change a port or another setting | [Guide, part 9](docs/guide.md#9-settings) |
| Solve a problem | [Guide, part 10](docs/guide.md#10-when-something-goes-wrong) |
| Know what each file in this repository does | [What each file does](docs/files.md) |

## License

MIT — see [LICENSE](LICENSE).
