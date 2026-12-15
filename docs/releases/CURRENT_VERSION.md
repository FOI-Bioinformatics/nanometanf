# Current version status

**Last updated:** 2026-12-15

---

## Recommended versions

### Release: v1.12.1 (2026-12-14)

Use this for new deployments. Requirements:

- Nextflow 26.10.8 or later (`manifest.nextflowVersion`)
- nf-schema 3.0.0 (resolved by Nextflow; must be in the plugin cache for an
  offline run)

What it changes against v1.12.0 (full list in the
[changelog](../../CHANGELOG.md)):

- `--validation_previous_aggregate` (with `--validation_only`): the entries
  of an earlier `validation_results.json` for organisms the launch does not
  check are carried over unchanged, so an on-demand check of one organism
  keeps the other organisms' results.
- BLAST checks at most `blast_max_reads` reads per task (default 500; 0
  checks every read). Above the cap a random subsample is drawn with a fixed
  seed; `blast_stats.json` states `reads_available` and `subsampled`, and
  minimap2 still aligns every read.
- A batch-mode chunk is named by its `batch_id` alone, so `-resume` reuses
  its tasks; real time keeps its time stamp.
- CHOPPER publishes the read counts it reports
  (`chopper/<sample>/counts/<sample>.<batch>.chopper_counts.txt`), so the
  reads before filtering are recorded.

### Development: v1.12.2dev

The `dev` branch. Parameters and output layout may change between commits;
use it for contributing or for testing fixes before a release.

---

## Nanometa Live compatibility

Nanometa Live and nanometanf are released together, and Nanometa Live
refuses a pipeline checkout below its floor by version.

| Nanometa Live        | nanometanf | Nextflow   |
| -------------------- | ---------- | ---------- |
| release after 0.20.x | 1.12.1     | >= 26.10.8 |
| 0.20.x               | 1.12.0     | >= 26.04.0 |
| 0.19.x               | 1.11.0     | >= 26.04.0 |
| 0.18.x               | 1.10.0     | >= 26.04.0 |
| 0.17.x               | 1.9.0      | >= 26.04.0 |

Nanometa Live's README holds the authoritative matrix.

---

## Version matrix

| Version     | Date       | Status                                                |
| ----------- | ---------- | ----------------------------------------------------- |
| v1.12.2dev  | --         | Development (`dev`)                                   |
| **v1.12.1** | 2026-12-14 | **Current release**                                   |
| v1.12.0     | 2026-11-24 | Superseded; Nanometa Live 0.20.x                      |
| v1.11.0     | 2026-09-10 | Superseded; batch chunking (first report per barcode) |
| v1.10.0     | 2026-09-04 | Superseded; assembly depth gate                       |
| v1.9.0      | 2026-09-03 | Superseded                                            |
| v1.8.0      | 2026-09-02 | Superseded; real-time stop and continue               |
| v1.7.1      | 2026-08-25 | Superseded                                            |
| v1.7.0      | 2026-08-19 | Superseded                                            |
| v1.6.1      | 2026-08-17 | Superseded                                            |
| v1.6.0      | 2026-08-15 | Superseded                                            |
| v1.5.0      | 2026-02-09 | Superseded                                            |
| v1.4.0      | 2025-11-09 | Superseded                                            |
| v1.3.0      | 2025-10-20 | **Broken: do not use** (parse-time error)             |

Dates are those of the git tags. Release notes from v1.6.0 on are in the
[changelog](../../CHANGELOG.md); the files in this folder cover v1.2.0 to
v1.5.0.

---

## Known issue: v1.3.0 is broken

v1.3.0 fails at parse time with `No such variable:
KRAKEN2_INCREMENTAL_CLASSIFIER`. v1.3.1 fixed it the same day. Details:
[`v1.3.0.md`](v1.3.0.md) and
[`docs/validation/v1.3.0_warning.md`](../validation/v1.3.0_warning.md).

---

## Installation

```bash
# Release
nextflow run foi-bioinformatics/nanometanf -r 1.12.1 \
    --input samplesheet.csv \
    --outdir results \
    --kraken2_db /path/to/kraken2_db \
    -profile conda

# Development
nextflow run foi-bioinformatics/nanometanf -r dev \
    --input samplesheet.csv \
    --outdir results \
    --kraken2_db /path/to/kraken2_db \
    -profile conda
```

`docker` and `singularity` profiles are also supported. Batch mode
classifies each sample in growing chunks by default (`batch_chunking`), so
every barcode has a preliminary report after one round; real-time mode
(`--realtime_mode`) always classifies incrementally. See
[`docs/usage.md`](../usage.md) and
[`docs/user/realtime_processing.md`](../user/realtime_processing.md).

---

## Upgrading

- **From v1.12.0:** install Nextflow 26.10.8 or later. No parameter was
  removed. A batch run started under v1.12.0 resumes none of its tasks under
  v1.12.1 (under v1.12.0 it resumed none either: every chunk carried its
  launch time); a batch run started under v1.12.1 does.
- **From v1.11.0 or earlier:** see the v1.12.0 section of the changelog
  (nf-schema 3.0.0, which validates values that are `false`, so a
  non-boolean parameter must not be sent as `false`).
- **From v1.5.0 or earlier:** see [`MIGRATION_GUIDE.md`](MIGRATION_GUIDE.md)
  and the changelog sections of each release in between.

---

## Quick links

- [Changelog](../../CHANGELOG.md)
- [Migration guide](MIGRATION_GUIDE.md)
- [Release process](../development/RELEASE_PROCESS.md)
- [GitHub releases](https://github.com/foi-bioinformatics/nanometanf/releases)

**Update frequency:** at each release.
