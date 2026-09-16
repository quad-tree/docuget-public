# docuget-public

Public shared assets for the Docuget platform — SQL migrations, database
bootstrap scripts, SAT catalogs, and JSON schemas that need to be fetched
without authentication by the CLI, workers, and imprint builds.

## Contents

### `sql/`

Database bootstrap files. Applied in order by `docuget video init-db`:

| File                     | Purpose                                                                                                                     |
| ------------------------ | --------------------------------------------------------------------------------------------------------------------------- |
| `prelude.sql`            | Core PL/pgSQL functions (`typeid_generate_text`, etc.). Must be applied **before** `prisma db push` or any migration.       |
| `042_video_index.sql`    | Video Index Pipeline tables: `video_source`, `video_transcript`, `video_segment`, `video_assembly` with multi-language FTS. |
| `grants/worker_role.sql` | Creates the `worker` database role and grants permissions on video tables. Edit the password before running.                |

### Bootstrap a new database

```bash
# 1. Apply the prelude (TypeID functions)
psql $DATABASE_URL -f sql/prelude.sql

# 2. Apply the video index migration
psql $DATABASE_URL -f sql/042_video_index.sql

# 3. Create the worker role + grants (edit password first!)
psql $SUPERUSER_URL -f sql/grants/worker_role.sql
```

Or use the CLI:

```bash
docuget video init-db --database-url=$DATABASE_URL
```

### `catalogs/` (planned)

SAT catalog files for Mexican electronic invoicing:

- Frequently-used product/service codes
- Regimen fiscal catalog
- Uso CFDI catalog

### `schemas/` (planned)

JSON schemas for validation:

- Video pack manifest
- EDL (Edit Decision List)
- Imprint manifest

## Fetching files

Files are available via GitHub raw URLs:

```
https://raw.githubusercontent.com/quad-tree/docuget-public/main/sql/prelude.sql
https://raw.githubusercontent.com/quad-tree/docuget-public/main/sql/042_video_index.sql
```

The Docuget CLI fetches from these URLs automatically when running
`docuget video init-db`.

## License

LGPL-3.0-or-later (matches the Docuget platform license).
