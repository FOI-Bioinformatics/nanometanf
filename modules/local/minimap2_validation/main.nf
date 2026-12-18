process MINIMAP2_VALIDATION {
    tag "${meta.id}:taxid${meta.taxid}"
    label 'process_medium'

    conda "${moduleDir}/environment.yml"
    container "${ workflow.containerEngine in ['singularity', 'apptainer'] && !task.ext.singularity_pull_docker_container ?
        'https://depot.galaxyproject.org/singularity/minimap2:2.28--he4a0461_0' :
        'quay.io/biocontainers/minimap2:2.28--he4a0461_0' }"

    input:
    tuple val(meta), path(reads), path(reference)
    val minimap2_preset
    val minimap2_min_mapq
    val validation_hit_rate_threshold
    val validation_identity_threshold

    output:
    tuple val(meta), path("*.paf"), emit: alignments
    tuple val(meta), path("*.minimap2_stats.json"), emit: stats
    path "versions.yml", emit: versions

    when:
    task.ext.when == null || task.ext.when

    script:
    def prefix = task.ext.prefix ?: "${meta.id}_taxid${meta.taxid}"
    def preset = task.ext.preset ?: minimap2_preset ?: "map-ont"
    def min_mapq = task.ext.min_mapq ?: minimap2_min_mapq ?: 10
    def hit_threshold = validation_hit_rate_threshold ?: 0.5
    def identity_threshold = validation_identity_threshold ?: 90.0
    // Shared confirmation floors. Hit rate and identity alone called a
    // single index-hopped read "confirmed": on a real negative control one
    // read covered 0.07% of the genome at 1x and still passed. These must
    // stay equal to nanometa_live's MIN_READS_FOR_CONFIRMED /
    // MIN_BREADTH_FOR_CONFIRMED; a cross-repo contract test asserts it.
    def min_reads = params.validation_min_reads ?: 10
    def min_breadth = params.validation_min_breadth ?: 0.05
    def sample_id = meta.id
    def taxid = meta.taxid
    """
    #!/bin/bash
    set -euo pipefail

    # Count input reads (handle gzipped files)
    if [[ "${reads}" == *.gz ]]; then
        TOTAL_READS=\$(gunzip -c "${reads}" | awk 'NR%4==1' | wc -l | tr -d ' ')
    else
        TOTAL_READS=\$(awk 'NR%4==1' "${reads}" | wc -l | tr -d ' ')
    fi

    if [ "\$TOTAL_READS" -gt 0 ]; then
        # Run minimap2 with a base-level alignment (-c), so the identity
        # below is measured (the de:f tag, and exact nmatch/alen columns).
        # Without -c the only identity is dv:f, an estimate from seed matches
        # that read 99.4% for reads whose base-level identity was 88.6% (the
        # air-gapped rig, 2026-12-18; BLAST gave 90 to 94% on the same reads).
        minimap2 \\
            -x ${preset} \\
            -c \\
            -t ${task.cpus} \\
            --secondary=no \\
            -o "${prefix}.paf" \\
            "${reference}" \\
            "${reads}"
    else
        # Create empty output if no reads
        touch "${prefix}.paf"
    fi

    # Generate minimap2 stats using awk
    # PAF format: qname qlen qstart qend strand tname tlen tstart tend nmatch alen mapq [tags...]
    # awk MUST read the sorted stream from stdin: the single-pass interval
    # merge below assumes ascending target starts. A trailing file argument
    # here makes awk read the unsorted PAF instead (understating breadth)
    # and leaves sort writing into a drained pipe -- SIGPIPE / exit 141 for
    # any PAF over the 64 KB pipe buffer. Regression-covered by the "real
    # run" nf-test in tests/main.nf.test.
    # Total length of the REFERENCE, every contig of it. The PAF names only
    # the contigs that carried an alignment, so summing tlen over the PAF
    # would shrink the denominator to the part of the genome that was hit and
    # overstate breadth on exactly the references this matters for.
    if [[ "${reference}" == *.gz ]]; then
        REF_TOTAL_LEN=\$(gunzip -c "${reference}" | awk '/^>/{next}{gsub(/[ \\t\\r]/,""); n+=length(\$0)} END{print n+0}')
    else
        REF_TOTAL_LEN=\$(awk '/^>/{next}{gsub(/[ \\t\\r]/,""); n+=length(\$0)} END{print n+0}' "${reference}")
    fi

    # Sorted by target NAME then target start: the single-pass interval merge
    # below runs per contig, so the stream must be grouped by contig and
    # ascending within it.
    sort -k6,6 -k8,8n "${prefix}.paf" | awk -v total_reads="\$TOTAL_READS" \
        -v min_mapq="${min_mapq}" \
        -v hit_threshold="${hit_threshold}" \
        -v identity_threshold="${identity_threshold}" \
        -v min_reads="${min_reads}" \
        -v min_breadth="${min_breadth}" \
        -v sample_id="${sample_id}" \
        -v taxid="${taxid}" \
        -v preset="${preset}" \
        -v ref_total_len="\$REF_TOTAL_LEN" \
        -v out_file="${prefix}.minimap2_stats.json" \
    'BEGIN { OFS="\\t" }
    NF >= 12 {
        qname = \$1
        qlen  = \$2 + 0
        qstart = \$3 + 0
        qend   = \$4 + 0
        tname  = \$6
        tlen   = \$7 + 0
        nmatch = \$10 + 0
        alen   = \$11 + 0
        mapq   = \$12 + 0

        # Track the longest reference contig seen. ref_name / ref_length
        # describe that one contig (the GUI labels its coverage plot with
        # them); the breadth denominator is the whole reference, below.
        if (tlen > ref_max_len) {
            ref_max_len  = tlen
            ref_max_name = tname
        }

        if (mapq >= min_mapq) {
            # Genome breadth: merge target intervals, PER CONTIG. Input
            # arrives sorted by target name then target start (see the sort
            # pipe), so one pass is enough -- awk has no portable sort.
            # NOTE: no apostrophe or quote may appear in this comment; the awk
            # program is a single-quoted shell string and one closes it.
            # The merge used to run over all contigs at once, as if the
            # reference were one sequence: position 500 of contig 2 was
            # treated as already covered by position 500 of contig 1, and the
            # result was divided by the LONGEST contig. Multi-contig
            # references are the normal case, and breadth is a conjunct of the
            # confirmed verdict. avg_coverage below is per-READ query coverage
            # and cannot answer how much of the genome was seen.
            tstart = \$8 + 0
            tend   = \$9 + 0
            if (tend > tstart && tend <= tlen) {
                aligned_bp += tend - tstart
                if (!have_iv || tname != cur_name) {
                    if (have_iv) covered_bp += cur_end - cur_start
                    cur_name = tname; cur_start = tstart; cur_end = tend; have_iv = 1
                } else if (tstart > cur_end) {
                    covered_bp += cur_end - cur_start
                    cur_start = tstart; cur_end = tend
                } else if (tend > cur_end) {
                    cur_end = tend
                }
            }

            # Deduplicate by read name
            if (!(qname in seen)) {
                seen[qname] = 1
                hits++
                mapq_sum += mapq
                mapq_n++

                # Identity from the base-level alignment: the gap-compressed
                # divergence de:f, else matches over the alignment block.
                # Never dv:f, the seed-based estimate (see the minimap2 call).
                identity = -1
                for (i = 13; i <= NF; i++) {
                    if (\$i ~ /^de:f:/) {
                        split(\$i, parts, ":")
                        de = parts[3] + 0
                        identity = (1.0 - de) * 100
                        break
                    }
                }
                if (identity < 0 && alen > 0) {
                    identity = nmatch / alen * 100
                }
                if (identity >= 0) {
                    id_sum += identity
                    id_n++
                }

                # Query coverage (absolute value handles reverse-strand coords)
                span = qend - qstart
                if (span < 0) span = -span
                if (qlen > 0) {
                    cov_sum += span / qlen
                    cov_n++
                }
            }
        }
    }
    END {
        if (ref_max_name == "") { ref_max_name = "unknown"; ref_max_len = 0 }
        hit_rate   = (total_reads > 0) ? hits / total_reads : 0.0
        avg_mapq   = (mapq_n > 0) ? mapq_sum / mapq_n : 0.0
        avg_id     = (id_n > 0) ? id_sum / id_n : 0.0
        avg_cov    = (cov_n > 0) ? cov_sum / cov_n : 0.0

        if (have_iv) covered_bp += cur_end - cur_start
        # Divided by the whole reference, not by its longest contig.
        breadth_denom = (ref_total_len > 0) ? ref_total_len : ref_max_len
        genome_breadth = (breadth_denom > 0) ? covered_bp / breadth_denom : 0.0
        local_depth    = (covered_bp > 0) ? aligned_bp / covered_bp : 0.0
        # Amplicon-like coverage -- a small share of the genome at high local
        # depth -- is legitimate and must not be downgraded for thin breadth.
        # Same test the GUI coverage plots use.
        concentrated = (genome_breadth <= 0.05 && local_depth >= 10 && covered_bp >= 200)

        if (hit_rate >= hit_threshold && avg_id >= identity_threshold \
            && hits >= min_reads \
            && (genome_breadth >= min_breadth || concentrated))
            status = "confirmed"
        else if (hit_rate >= hit_threshold * 0.5 || avg_id >= identity_threshold * 0.9)
            status = "uncertain"
        else
            status = "rejected"

        # Newline escapes here MUST be doubled. Groovy unescapes one
        # level when expanding the script block, so backslash-backslash-n
        # in the source reaches bash as backslash-n, which awk then
        # interprets as a newline. A single backslash-n in the source
        # would expand to a literal newline at Groovy parse time and
        # break the awk string literal.
        printf "{\\n" > out_file
        printf "  \\"sample_id\\": \\"%s\\",\\n", sample_id > out_file
        printf "  \\"taxid\\": %s,\\n", taxid > out_file
        printf "  \\"validation_method\\": \\"minimap2\\",\\n" > out_file
        printf "  \\"total_reads\\": %d,\\n", total_reads > out_file
        printf "  \\"mapped_reads\\": %d,\\n", hits > out_file
        printf "  \\"hit_rate\\": %.6f,\\n", hit_rate > out_file
        printf "  \\"avg_mapq\\": %.2f,\\n", avg_mapq > out_file
        printf "  \\"avg_identity\\": %.2f,\\n", avg_id > out_file
        printf "  \\"avg_coverage\\": %.4f,\\n", avg_cov > out_file
        printf "  \\"genome_breadth\\": %.6f,\\n", genome_breadth > out_file
        printf "  \\"validation_status\\": \\"%s\\",\\n", status > out_file
        printf "  \\"ref_name\\": \\"%s\\",\\n", ref_max_name > out_file
        printf "  \\"ref_length\\": %d,\\n", ref_max_len > out_file
        printf "  \\"ref_total_length\\": %d,\\n", breadth_denom > out_file
        printf "  \\"covered_bases\\": %d,\\n", covered_bp > out_file
        printf "  \\"parameters\\": {\\"preset\\": \\"%s\\", \\"min_mapq\\": %s}\\n", preset, min_mapq > out_file
        printf "}\\n" > out_file

        printf "Minimap2 validation: %d/%d mapped (%.1f%%), avg identity %.1f%%, status: %s\\n", \
            hits, total_reads, hit_rate * 100, avg_id, status > "/dev/stderr"
    }'

    cat <<-END_VERSIONS > versions.yml
"${task.process}":
    minimap2: \$(minimap2 --version)
END_VERSIONS
    """

    stub:
    def prefix = task.ext.prefix ?: "${meta.id}_taxid${meta.taxid}"
    """
    touch "${prefix}.paf"
    cat > "${prefix}.minimap2_stats.json" << EOF
{
    "sample_id": "${meta.id}",
    "taxid": ${meta.taxid},
    "validation_method": "minimap2",
    "total_reads": 0,
    "mapped_reads": 0,
    "hit_rate": 0.0,
    "avg_mapq": 0.0,
    "avg_identity": 0.0,
    "avg_coverage": 0.0,
    "ref_total_length": 0,
    "covered_bases": 0,
    "validation_status": "stub"
}
EOF

    cat <<-END_VERSIONS > versions.yml
"${task.process}":
    minimap2: 2.28
END_VERSIONS
    """
}
