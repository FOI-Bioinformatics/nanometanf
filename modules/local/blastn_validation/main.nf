process BLASTN_VALIDATION {
    tag "${meta.id}:taxid${meta.taxid}"
    label 'process_medium'

    conda "${moduleDir}/environment.yml"
    container "${ workflow.containerEngine in ['singularity', 'apptainer'] && !task.ext.singularity_pull_docker_container ?
        'oras://community.wave.seqera.io/library/blast_seqtk_python:715d4e9ba7a16599' :
        'community.wave.seqera.io/library/blast_seqtk_python:0c6e3044e41ecb64' }"

    input:
    tuple val(meta), path(reads), path(reference)
    val blast_evalue
    val blast_perc_identity
    val blast_max_target_seqs
    val validation_hit_rate_threshold
    val validation_identity_threshold

    output:
    tuple val(meta), path("*.blast.tsv"), emit: results
    tuple val(meta), path("*.blast_stats.json"), emit: stats
    path "versions.yml", emit: versions

    when:
    task.ext.when == null || task.ext.when

    script:
    def prefix = task.ext.prefix ?: "${meta.id}_taxid${meta.taxid}"
    def evalue = task.ext.evalue ?: blast_evalue ?: "1e-10"
    def perc_identity = task.ext.perc_identity ?: blast_perc_identity ?: 90
    def max_target_seqs = task.ext.max_target_seqs ?: blast_max_target_seqs ?: 1
    def hit_threshold = validation_hit_rate_threshold ?: 0.5
    def identity_threshold = validation_identity_threshold ?: 90.0
    def min_reads = params.validation_min_reads ?: 10
    // 0 is a real value (check every read), so test for null, not truthiness.
    def max_reads = params.blast_max_reads != null ? params.blast_max_reads as int : 500
    def sample_id = meta.id
    def taxid = meta.taxid
    """
    #!/bin/bash
    set -euo pipefail

    # Convert FASTQ to FASTA for BLAST
    seqtk seq -A "${reads}" > all_reads.fasta

    # Count sequences. `grep -c` prints 0 AND exits 1 on no match, so the
    # old `|| echo 0` appended a second line and the count became "0\\n0" --
    # which made the arithmetic test below print "integer expression expected"
    # and only happened to reach the right branch. `|| true` keeps the count,
    # and the default fills in if grep produced nothing at all.
    READS_AVAILABLE=\$(grep -c "^>" all_reads.fasta || true)
    READS_AVAILABLE=\${READS_AVAILABLE:-0}

    # BLAST against a large reference costs about a second per read (7,843
    # reads against a ~350 Mb plant genome took 1 h 38 min). Above
    # blast_max_reads the task checks a random subsample of that size. The
    # seed is fixed, so a resumed or repeated task draws the same reads.
    # minimap2 is not subsampled.
    MAX_READS=${max_reads}
    if [ "\$MAX_READS" -gt 0 ] && [ "\$READS_AVAILABLE" -gt "\$MAX_READS" ]; then
        seqtk sample -s 11 all_reads.fasta "\$MAX_READS" > query.fasta
        SUBSAMPLED=True
    else
        mv all_reads.fasta query.fasta
        SUBSAMPLED=False
    fi
    TOTAL_READS=\$(grep -c "^>" query.fasta || true)
    TOTAL_READS=\${TOTAL_READS:-0}

    # Determine if reference is a FASTA file or pre-built BLAST database
    # Check for BLAST database index files (.nhr, .nin, .nsq)
    BLAST_DB=""
    if [[ -f "${reference}.nhr" ]] || [[ -f "${reference}.nin" ]] || [[ -f "${reference}.nsq" ]]; then
        # Pre-built BLAST database
        BLAST_DB="${reference}"
    elif [[ "${reference}" == *.fasta ]] || [[ "${reference}" == *.fa ]] || [[ "${reference}" == *.fna ]] || [[ "${reference}" == *.fasta.gz ]] || [[ "${reference}" == *.fa.gz ]]; then
        # FASTA file - need to create BLAST database
        echo "Creating BLAST database from FASTA file..." >&2

        # Handle gzipped files
        if [[ "${reference}" == *.gz ]]; then
            if ! gunzip -c "${reference}" > reference_unzipped.fasta; then
                echo "ERROR: Failed to decompress reference file: ${reference}" >&2
                exit 1
            fi
            REF_FASTA="reference_unzipped.fasta"
        else
            REF_FASTA="${reference}"
        fi

        # Verify FASTA file is not empty
        if [ ! -s "\$REF_FASTA" ]; then
            echo "ERROR: Reference FASTA file is empty: \$REF_FASTA" >&2
            exit 1
        fi

        # Create BLAST database
        makeblastdb -in "\$REF_FASTA" -dbtype nucl -out blast_db -title "validation_ref"
        BLAST_DB="blast_db"
    else
        # Assume it's a database path without extension
        BLAST_DB="${reference}"
        # Validate the database exists by checking for at least one index file
        if [[ ! -f "\${BLAST_DB}.nhr" ]] && [[ ! -f "\${BLAST_DB}.nin" ]] && [[ ! -f "\${BLAST_DB}.nsq" ]] && \\
           [[ ! -f "\${BLAST_DB}.00.nhr" ]] && [[ ! -f "\${BLAST_DB}.nal" ]]; then
            echo "ERROR: BLAST database not found or invalid: \${BLAST_DB}" >&2
            echo "Expected one of: \${BLAST_DB}.nhr, \${BLAST_DB}.nin, \${BLAST_DB}.nsq, or multi-volume database" >&2
            exit 1
        fi
    fi

    if [ "\$TOTAL_READS" -gt 0 ]; then
        # Run BLAST
        blastn \\
            -query query.fasta \\
            -db "\$BLAST_DB" \\
            -out "${prefix}.blast.tsv" \\
            -outfmt "6 qseqid sseqid pident length mismatch gapopen qstart qend sstart send evalue bitscore qlen slen qcovs" \\
            -evalue ${evalue} \\
            -max_target_seqs ${max_target_seqs} \\
            -perc_identity ${perc_identity} \\
            -num_threads ${task.cpus}
    else
        # Create empty output if no reads
        touch "${prefix}.blast.tsv"
    fi

    # Generate BLAST stats using Python
    python3 << EOF
import json
import sys
from pathlib import Path

blast_file = "${prefix}.blast.tsv"
# total_reads is the number of reads BLAST checked, the denominator of
# hit_rate; reads_available is the number the task was given.
total_reads = \$TOTAL_READS
reads_available = \$READS_AVAILABLE
subsampled = \$SUBSAMPLED

# Parse BLAST results.
# Dedupe by qseqid (column 0): blastn keeps unlimited HSPs per query
# by default, so a single read can contribute multiple rows. Counting
# every row inflates hit_rate beyond 1.0 (observed 1.31 = 654 HSPs /
# 499 reads on 2026-04-30 e2e), and the dashboard renders that as
# "1.3% Confirmed" -- counter-intuitive in clinical use. Counting
# only the first HSP per qseqid matches the minimap2 module's
# per-read deduplication (seen set at minimap2_validation/main.nf:88)
# and bounds hit_rate to [0, 1].
hits = 0
seen = set()
identities = []
coverages = []
evalues = []

with open(blast_file) as f:
    for line in f:
        cols = line.strip().split('\\t')
        if len(cols) >= 15:
            qseqid = cols[0]
            if qseqid in seen:
                continue
            seen.add(qseqid)
            hits += 1
            identities.append(float(cols[2]))  # pident
            coverages.append(float(cols[14]) / 100.0)  # qcovs (convert % to fraction)
            evalues.append(float(cols[10]))  # evalue

# Calculate statistics
hit_rate = hits / total_reads if total_reads > 0 else 0.0
avg_identity = sum(identities) / len(identities) if identities else 0.0
avg_coverage = sum(coverages) / len(coverages) if coverages else 0.0
min_evalue = min(evalues) if evalues else 1.0

# Determine validation status based on thresholds
hit_threshold = ${hit_threshold}
identity_threshold = ${identity_threshold}

# A confirmation needs read support as well as percentages: at low n the
# percentages are unstable, and one index-hopped read at 97% identity used to
# be "confirmed". Must stay equal to nanometa_live's MIN_READS_FOR_CONFIRMED;
# a cross-repo contract test asserts it.
min_reads = ${min_reads}

if hit_rate >= hit_threshold and avg_identity >= identity_threshold and hits >= min_reads:
    status = "confirmed"
elif hit_rate >= hit_threshold * 0.5 or avg_identity >= identity_threshold * 0.9:
    status = "uncertain"
else:
    status = "rejected"

stats = {
    "sample_id": "${sample_id}",
    "taxid": ${taxid},
    "validation_method": "blast",
    "total_reads": total_reads,
    "reads_available": reads_available,
    "subsampled": subsampled,
    "blast_hits": hits,
    "hit_rate": round(hit_rate, 6),
    "avg_identity": round(avg_identity, 2),
    "avg_coverage": round(avg_coverage, 4),
    "min_evalue": min_evalue,
    "validation_status": status,
    "thresholds": {
        "evalue": "${evalue}",
        "perc_identity": ${perc_identity},
        "max_target_seqs": ${max_target_seqs}
    }
}

with open("${prefix}.blast_stats.json", "w") as out:
    json.dump(stats, out, indent=2)

if subsampled:
    print(f"BLAST checked a random {total_reads} of {reads_available} reads", file=sys.stderr)
print(f"BLAST validation: {hits}/{total_reads} hits ({hit_rate*100:.1f}%), avg identity {avg_identity:.1f}%, status: {status}", file=sys.stderr)
EOF

    # versions.yml: each value MUST be a single line. seqtk writes its
    # help (Version: 1.4-rNNN ...) to stderr; on some builds the help
    # mentions "Version:" more than once, so grep -oE returned a multi-
    # line scalar that broke the YAML parser at the next module's
    # `python:` key (the embedded newline pushed the python line to an
    # over-indented position relative to the mapping). ``head -n1``
    # constrains the substitution to the first match; ``tr -d '\\n'``
    # is belt-and-braces against any trailing whitespace from sed.
    cat <<-END_VERSIONS > versions.yml
"${task.process}":
    blastn: \$(blastn -version 2>&1 | head -n1 | sed 's/blastn: //' | tr -d '\\n')
    seqtk: \$(seqtk 2>&1 | grep -oE 'Version: [0-9.]+' | head -n1 | sed 's/Version: //' | tr -d '\\n' || echo "1.4")
    python: \$(python3 --version 2>&1 | head -n1 | sed 's/Python //' | tr -d '\\n')
END_VERSIONS
    """

    stub:
    def prefix = task.ext.prefix ?: "${meta.id}_taxid${meta.taxid}"
    def sample_id = meta.id
    def taxid = meta.taxid
    """
    touch "${prefix}.blast.tsv"
    cat > "${prefix}.blast_stats.json" << EOF
{
    "sample_id": "${sample_id}",
    "taxid": ${taxid},
    "validation_method": "blast",
    "total_reads": 0,
    "reads_available": 0,
    "subsampled": false,
    "blast_hits": 0,
    "hit_rate": 0.0,
    "avg_identity": 0.0,
    "avg_coverage": 0.0,
    "min_evalue": 1.0,
    "validation_status": "stub"
}
EOF

    cat <<-END_VERSIONS > versions.yml
"${task.process}":
    blastn: 2.16.0
    seqtk: 1.4
    python: 3.11.0
END_VERSIONS
    """
}
