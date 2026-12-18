// Maintain a run-so-far cumulative view of per-(sample, taxid) validation
// results during realtime processing. Every batch seen so far for the
// (sample, taxid) pair is merged and the statistics are recomputed over the
// merged set, mirroring the schema of MINIMAP2_VALIDATION / BLASTN_VALIDATION.
// Coverage breadth is recomputed (it is not additive); total_reads is summed
// across the batch stats because it is not present in the alignment files.
//
// The batch set arrives through the channel, from CumulativeBatchAccumulator.
// An earlier version instead read the PRIOR cumulative file out of
// params.outdir -- the module's own output path -- which raced the task that
// writes it and silently dropped batches. Nothing in this module may read the
// publish directory: the result must be a pure function of its inputs, so that
// a concurrent or late aggregation can only ever be less complete, never wrong.
process VALIDATION_CUMULATIVE_AGGREGATOR {
    tag "${meta.id}:taxid${taxid}:${method}"
    label 'process_single'

    conda "${moduleDir}/environment.yml"
    container "${ workflow.containerEngine in ['singularity', 'apptainer'] && !task.ext.singularity_pull_docker_container ?
        'https://depot.galaxyproject.org/singularity/python:3.12' :
        'quay.io/biocontainers/python:3.12' }"

    input:
    // Every batch result for this (sample, taxid) carries the SAME basename
    // (<prefix>.paf / <prefix>.*_stats.json), which is also the cumulative
    // output name. The indexed stageAs patterns solve both problems at once:
    // the '*' is replaced with a per-file index so same-named batch files do
    // not collide in the work directory, and the generic prefix keeps them out
    // of the output matching set (an input sharing the output name is excluded
    // from it, giving "Missing output file").
    tuple val(meta), val(taxid),
        path(batch_files, stageAs: 'batch_input_*'),
        path(batch_stats, stageAs: 'batch_stats_*')
    val method

    output:
    tuple val(meta), val(taxid), path("${meta.id}_taxid${taxid}.paf"),       optional: true, emit: minimap2_cumulative
    tuple val(meta), val(taxid), path("${meta.id}_taxid${taxid}.blast.tsv"), optional: true, emit: blast_cumulative
    tuple val(meta), val(taxid), path("*_stats.json"),                                       emit: stats
    path "versions.yml",                                                                     emit: versions

    when:
    task.ext.when == null || task.ext.when

    script:
    def prefix = "${meta.id}_taxid${taxid}"
    def sample_id = meta.id
    def min_mapq = params.minimap2_min_mapq ?: 10
    def preset = params.minimap2_preset ?: "map-ont"
    def hit_threshold = params.validation_hit_rate_threshold ?: 0.5
    def identity_threshold = params.validation_identity_threshold ?: 90.0
    // Shared confirmation floors -- the same contract MINIMAP2_VALIDATION /
    // BLASTN_VALIDATION apply, and nanometa_live's MIN_READS_FOR_CONFIRMED /
    // MIN_BREADTH_FOR_CONFIRMED mirror (pinned by the cross-repo contract
    // test). This module was the fourth verdict site and the one the
    // 2026-08-18 contract fix missed: in realtime mode it REWRITES the flat
    // per-pair stats every batch with a status computed from hit rate and
    // identity alone, so a single index-hopped read in a negative control
    // shipped as "confirmed" for a Tier 1 select agent -- the exact defect
    // fixed that morning in the per-batch modules, resurfacing one layer up.
    def min_reads = params.validation_min_reads ?: 10
    def min_breadth = params.validation_min_breadth ?: 0.05
    def blast_evalue = params.blast_evalue ?: "1e-10"
    def blast_perc_identity = params.blast_perc_identity ?: 90
    def blast_max_target_seqs = params.blast_max_target_seqs ?: 1
    if (method == 'minimap2') {
        """
        #!/bin/bash
        set -euo pipefail

        # Merge every batch PAF seen so far for this (sample, taxid). The
        # per-read dedup in the recompute below collapses any duplicate primary
        # alignments seen across batches.
        : > merged.paf
        for batch_paf in batch_input_*; do
            if [ -s "\$batch_paf" ]; then cat "\$batch_paf" >> merged.paf; fi
        done
        cp merged.paf "${prefix}.paf"

        python3 << 'PYEOF'
import json
from pathlib import Path

min_mapq = ${min_mapq}
hit_threshold = ${hit_threshold}
identity_threshold = ${identity_threshold}
min_reads = ${min_reads}
min_breadth = ${min_breadth}

def stats_of(path):
    if path and Path(path).exists() and Path(path).stat().st_size > 0:
        try:
            doc = json.load(open(path))
            return doc if isinstance(doc, dict) else {}
        except Exception:
            return {}
    return {}

batch_stats = [stats_of(p) for p in sorted(Path(".").glob("batch_stats_*"))]

# total_reads is the per-batch classified-read count and is NOT in the PAF, so
# sum it over the batch stats. Summing the batch set rather than carrying a
# running total means a re-run of the same batch cannot inflate the figure.
cum_total = sum(int(d.get("total_reads", 0) or 0) for d in batch_stats)

# The whole reference's length, as MINIMAP2_VALIDATION measured it from the
# reference FASTA. The PAF names only the contigs that carried an alignment,
# so the fallback below (summing distinct contig lengths in the merged PAF) can
# only overstate breadth; it is used when no batch recorded the total.
ref_total_from_stats = max(
    [int(d.get("ref_total_length", 0) or 0) for d in batch_stats] or [0])

seen = set()
hits = 0
mapq_sum = 0.0; mapq_n = 0
id_sum = 0.0; id_n = 0
cov_sum = 0.0; cov_n = 0
ref_max_len = 0; ref_max_name = ""
# Breadth intervals PER CONTIG. Merging every contig's intervals in one list
# treats the reference as a single sequence -- position 500 of contig 2 counts
# as already covered by position 500 of contig 1 -- and the result was divided
# by the longest contig. Multi-contig references are the normal case, and
# breadth is a conjunct of "confirmed".
intervals_by_contig = {}
contig_lengths = {}
aligned_bp = 0

with open("merged.paf") as fh:
    for line in fh:
        cols = line.rstrip("\\n").split("\\t")
        if len(cols) < 12:
            continue
        qname = cols[0]
        qlen = int(cols[1]); qstart = int(cols[2]); qend = int(cols[3])
        tname = cols[5]; tlen = int(cols[6])
        tstart = int(cols[7]); tend = int(cols[8])
        nmatch = int(cols[9]); alen = int(cols[10]); mapq = int(cols[11])
        if tlen > ref_max_len:
            ref_max_len = tlen; ref_max_name = tname
        contig_lengths[tname] = max(contig_lengths.get(tname, 0), tlen)
        if mapq >= min_mapq:
            # Genome breadth intervals: every mapq-passing alignment
            # contributes (mirrors MINIMAP2_VALIDATION's awk, which adds
            # intervals before the per-read dedup).
            if tend > tstart and tend <= tlen:
                intervals_by_contig.setdefault(tname, []).append((tstart, tend))
                aligned_bp += tend - tstart
            if qname not in seen:
                seen.add(qname)
                hits += 1
                mapq_sum += mapq; mapq_n += 1
                identity = -1.0
                # de:f, the base-level divergence MINIMAP2_VALIDATION's -c
                # alignment writes; never dv:f, a seed-based estimate.
                for tag in cols[12:]:
                    if tag.startswith("de:f:"):
                        identity = (1.0 - float(tag.split(":")[2])) * 100.0
                        break
                if identity < 0 and alen > 0:
                    identity = nmatch / alen * 100.0
                if identity >= 0:
                    id_sum += identity; id_n += 1
                span = abs(qend - qstart)
                if qlen > 0:
                    cov_sum += span / qlen; cov_n += 1

# Genome breadth over the merged batch set: interval-merge within each contig,
# not additive -- the same measure MINIMAP2_VALIDATION emits per batch and
# nanometa_live's paf_breadth() recomputes from the cumulative PAF.
covered_bp = 0
for contig in sorted(intervals_by_contig):
    cur_start = cur_end = None
    for s, e in sorted(intervals_by_contig[contig]):
        if cur_start is None:
            cur_start, cur_end = s, e
        elif s > cur_end:
            covered_bp += cur_end - cur_start
            cur_start, cur_end = s, e
        elif e > cur_end:
            cur_end = e
    if cur_start is not None:
        covered_bp += cur_end - cur_start

if ref_max_name == "":
    ref_max_name = "unknown"; ref_max_len = 0
# Divided by the whole reference, not by its longest contig.
breadth_denom = ref_total_from_stats or sum(contig_lengths.values())
genome_breadth = covered_bp / breadth_denom if breadth_denom > 0 else 0.0
local_depth = aligned_bp / covered_bp if covered_bp > 0 else 0.0
# Amplicon-like coverage -- a small share of the genome at high local depth --
# is legitimate and must stay confirmable. Same rule as the per-batch module
# and the GUI coverage plots.
concentrated = genome_breadth <= 0.05 and local_depth >= 10 and covered_bp >= 200

hit_rate = hits / cum_total if cum_total > 0 else 0.0
avg_mapq = mapq_sum / mapq_n if mapq_n > 0 else 0.0
avg_id = id_sum / id_n if id_n > 0 else 0.0
avg_cov = cov_sum / cov_n if cov_n > 0 else 0.0
if (hit_rate >= hit_threshold and avg_id >= identity_threshold
        and hits >= min_reads
        and (genome_breadth >= min_breadth or concentrated)):
    status = "confirmed"
elif hit_rate >= hit_threshold * 0.5 or avg_id >= identity_threshold * 0.9:
    status = "uncertain"
else:
    status = "rejected"

stats = {
    "sample_id": "${sample_id}",
    "taxid": ${taxid},
    "validation_method": "minimap2",
    "total_reads": cum_total,
    "mapped_reads": hits,
    "hit_rate": round(hit_rate, 6),
    "avg_mapq": round(avg_mapq, 2),
    "avg_identity": round(avg_id, 2),
    "avg_coverage": round(avg_cov, 4),
    "genome_breadth": round(genome_breadth, 6),
    "validation_status": status,
    "ref_name": ref_max_name,
    "ref_length": ref_max_len,
    "ref_total_length": breadth_denom,
    "covered_bases": covered_bp,
    "parameters": {"preset": "${preset}", "min_mapq": ${min_mapq}},
}
with open("${prefix}.minimap2_stats.json", "w") as out:
    json.dump(stats, out, indent=2)
PYEOF

        cat <<-END_VERSIONS > versions.yml
"${task.process}":
    python: \$(python3 --version | sed 's/Python //')
END_VERSIONS
        """
    } else {
        """
        #!/bin/bash
        set -euo pipefail

        # Merge every batch BLAST table seen so far for this (sample, taxid).
        # The per-qseqid dedup in the recompute keeps the merged hit set
        # well-defined.
        : > merged.blast.tsv
        for batch_tsv in batch_input_*; do
            if [ -s "\$batch_tsv" ]; then cat "\$batch_tsv" >> merged.blast.tsv; fi
        done
        cp merged.blast.tsv "${prefix}.blast.tsv"

        python3 << 'PYEOF'
import json
from pathlib import Path

hit_threshold = ${hit_threshold}
identity_threshold = ${identity_threshold}
min_reads = ${min_reads}

def batch_stats_of(path):
    if path and Path(path).exists() and Path(path).stat().st_size > 0:
        try:
            return json.load(open(path))
        except Exception:
            return {}
    return {}

# total_reads is what BLAST checked in a batch (a subsample above
# blast_max_reads), the denominator of hit_rate; reads_available is what the
# batch had. A batch written before reads_available existed checked them all.
batches = [batch_stats_of(p) for p in sorted(Path(".").glob("batch_stats_*"))]
cum_total = sum(int(b.get("total_reads", 0) or 0) for b in batches)
cum_available = sum(int(b.get("reads_available", b.get("total_reads", 0)) or 0)
                    for b in batches)
subsampled = any(bool(b.get("subsampled")) for b in batches)

hits = 0
seen = set()
identities = []
coverages = []
evalues = []
with open("merged.blast.tsv") as fh:
    for line in fh:
        cols = line.strip().split("\\t")
        if len(cols) >= 15:
            qseqid = cols[0]
            if qseqid in seen:
                continue
            seen.add(qseqid)
            hits += 1
            identities.append(float(cols[2]))
            coverages.append(float(cols[14]) / 100.0)
            evalues.append(float(cols[10]))

hit_rate = hits / cum_total if cum_total > 0 else 0.0
avg_identity = sum(identities) / len(identities) if identities else 0.0
avg_coverage = sum(coverages) / len(coverages) if coverages else 0.0
min_evalue = min(evalues) if evalues else 1.0
# min_reads floor as in BLASTN_VALIDATION: percentages are unstable at low n,
# and a single index-hopped read at 100% hit rate must not confirm. Breadth is
# deliberately not applied to BLAST (qcovs is per-read query coverage).
if (hit_rate >= hit_threshold and avg_identity >= identity_threshold
        and hits >= min_reads):
    status = "confirmed"
elif hit_rate >= hit_threshold * 0.5 or avg_identity >= identity_threshold * 0.9:
    status = "uncertain"
else:
    status = "rejected"

stats = {
    "sample_id": "${sample_id}",
    "taxid": ${taxid},
    "validation_method": "blast",
    "total_reads": cum_total,
    "reads_available": cum_available,
    "subsampled": subsampled,
    "blast_hits": hits,
    "hit_rate": round(hit_rate, 6),
    "avg_identity": round(avg_identity, 2),
    "avg_coverage": round(avg_coverage, 4),
    "min_evalue": min_evalue,
    "validation_status": status,
    "thresholds": {
        "evalue": "${blast_evalue}",
        "perc_identity": ${blast_perc_identity},
        "max_target_seqs": ${blast_max_target_seqs},
    },
}
with open("${prefix}.blast_stats.json", "w") as out:
    json.dump(stats, out, indent=2)
PYEOF

        cat <<-END_VERSIONS > versions.yml
"${task.process}":
    python: \$(python3 --version | sed 's/Python //')
END_VERSIONS
        """
    }

    stub:
    def prefix = "${meta.id}_taxid${taxid}"
    if (method == 'minimap2') {
        """
        touch "${prefix}.paf"
        echo '{"sample_id": "${meta.id}", "taxid": ${taxid}, "validation_method": "minimap2", "total_reads": 0, "mapped_reads": 0, "hit_rate": 0.0, "avg_mapq": 0.0, "avg_identity": 0.0, "avg_coverage": 0.0, "validation_status": "rejected", "ref_name": "unknown", "ref_length": 0, "ref_total_length": 0, "covered_bases": 0, "parameters": {"preset": "map-ont", "min_mapq": 10}}' > "${prefix}.minimap2_stats.json"

        cat <<-END_VERSIONS > versions.yml
"${task.process}":
    python: \$(python3 --version | sed 's/Python //')
END_VERSIONS
        """
    } else {
        """
        touch "${prefix}.blast.tsv"
        echo '{"sample_id": "${meta.id}", "taxid": ${taxid}, "validation_method": "blast", "total_reads": 0, "reads_available": 0, "subsampled": false, "blast_hits": 0, "hit_rate": 0.0, "avg_identity": 0.0, "avg_coverage": 0.0, "min_evalue": 1.0, "validation_status": "rejected", "thresholds": {"evalue": "1e-10", "perc_identity": 90, "max_target_seqs": 1}}' > "${prefix}.blast_stats.json"

        cat <<-END_VERSIONS > versions.yml
"${task.process}":
    python: \$(python3 --version | sed 's/Python //')
END_VERSIONS
        """
    }
}
