#!/bin/bash
#===============================================================================
# PostgreSQL 数据库巡检报告脚本 v1.0
# 用法: bash pg_health_check.sh [PGDATA_PATH]
#   或  bash pg_health_check.sh          (使用环境变量 PGDATA)
#===============================================================================

set -o pipefail
set +e

# ==================== 工具函数 ====================
has_cmd() { command -v "$1" >/dev/null 2>&1; }

md_line()        { printf '%s\n' "$1" >> "$REPORT_FILE"; }
md_block_start() { printf '%s\n' '```' >> "$REPORT_FILE"; }
md_block_end()   { printf '%s\n' '```' >> "$REPORT_FILE"; }
md_cmd()         { "$@" >> "$REPORT_FILE" 2>&1; }
md_cmd_sh()      { sh -c "$1" >> "$REPORT_FILE" 2>&1; }

progress() { printf '[%s] %s\n' "$(date +'%Y-%m-%d %H:%M:%S')" "$1" | tee -a "$LOG_FILE"; }
log_warn() { printf '[WARN] %s\n' "$1" | tee -a "$LOG_FILE"; }

sleep_progress() {
    local total="$1" msg="$2" step=2 i=0
    while [ "$i" -lt "$total" ]; do
        progress "$msg ($((total - i))s)"
        sleep "$step"
        i=$((i + step))
    done
}

is_uint() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
        *)           return 0 ;;
    esac
}

bytes_to_human_km() {
    local v="$1"
    if ! is_uint "$v"; then printf '%s' "$v"; return 0; fi
    awk -v v="$v" '
    function fmt(x, s){ if (x == int(x)) return int(x) s; return sprintf("%.2f", x) s }
    BEGIN{
        if (v >= 1073741824) { print fmt(v/1073741824, "G"); exit }
        if (v >= 1048576)    { print fmt(v/1048576,    "M"); exit }
        if (v >= 1024)       { print fmt(v/1024,       "K"); exit }
        print v
    }'
}

# ==================== Markdown 表格辅助 ====================
md_table_from_tsv() {
    local tsv_file="$1"
    awk -F'\t' '
    NR==1{
        printf "|"
        for(i=1;i<=NF;i++){ gsub(/\r/,"",$i); gsub(/\|/,"\\|",$i); printf " %s |",$i }
        printf "\n|"
        for(i=1;i<=NF;i++){ printf " --- |" }
        printf "\n"
        next
    }
    {
        printf "|"
        for(i=1;i<=NF;i++){ gsub(/\r/,"",$i); gsub(/\|/,"\\|",$i); printf " %s |",$i }
        printf "\n"
    }' "$tsv_file" >> "$REPORT_FILE"
}

# ==================== PostgreSQL 执行辅助 ====================
psql_run() {
    "$PSQL_BIN" --pset=pager=off -q -A -t "$@"
}

psql_try() {
    "$PSQL_BIN" --pset=pager=off -q -A -t "$@" 2>/dev/null || true
}

psql_tsv_to_md_table() {
    local query="$1" tmpfile
    tmpfile="$(mktemp /tmp/pg_tsv.XXXXXX)" || { log_warn "psql_tsv_to_md_table: mktemp 失败，跳过查询"; return 0; }
    "$PSQL_BIN" --pset=pager=off -q -t -A -F $'\t' -c "$query" > "$tmpfile" 2>>"$LOG_FILE" || true
    md_table_from_tsv "$tmpfile"
    rm -f "$tmpfile"
}

psql_vertical_to_codeblock() {
    local query="$1"
    md_block_start
    "$PSQL_BIN" --pset=pager=off -q -c "$query" >> "$REPORT_FILE" 2>&1 || true
    md_block_end
}

pg_setting() {
    psql_try "SELECT setting FROM pg_settings WHERE name='$1'" | tr -d '\r'
}

pg_version_num() {
    cat "$PGDATA/PG_VERSION" 2>/dev/null | tr -d '\r'
}

is_pg_9x() {
    local ver
    ver=$(pg_version_num)
    [[ "$ver" == 9.* ]]
}

# ==================== 模块化执行封装 ====================
run_module() {
    local module_name="$1"
    local func_name="$2"
    local t_start t_end elapsed rc=0

    progress "执行模块: ${module_name}"
    t_start=$(date +%s 2>/dev/null || echo 0)

    if ! ${func_name} 2>>"${LOG_FILE}"; then
        rc=1
        log_warn "模块 [${module_name}] 执行出现异常，已跳过，继续后续采集"
        md_line ""
        md_line "> ⚠️ 模块 **${module_name}** 采集异常，请查看日志: ${LOG_FILE}"
        md_line ""
    fi

    t_end=$(date +%s 2>/dev/null || echo 0)
    elapsed=$((t_end - t_start))
    if [ "$rc" -eq 0 ]; then
        printf '[OK]   模块 %-30s 完成，耗时 %ds\n' "${module_name}" "${elapsed}" | tee -a "${LOG_FILE}"
    else
        printf '[FAIL] 模块 %-30s 异常，耗时 %ds\n' "${module_name}" "${elapsed}" | tee -a "${LOG_FILE}"
    fi
}

# ==================== 模块1: 系统信息 ====================
collect_sys_info() {
    md_line "## 系统信息"
    md_line ""
    md_line "### 主机与内核"
    md_block_start
    has_cmd hostname && md_cmd hostname -s
    has_cmd uname   && md_cmd uname -a
    md_block_end
    md_line ""

    md_line "### 网络与磁盘"
    md_block_start
    has_cmd ip      && md_cmd ip addr show || { has_cmd ifconfig && md_cmd ifconfig; }
    has_cmd df      && md_cmd df -HT
    has_cmd lsblk   && md_cmd lsblk -d -o name,rota
    md_block_end
    md_line ""

    md_line "### 资源与IO"
    md_block_start
    [ -f /proc/meminfo ] && md_cmd cat /proc/meminfo
    has_cmd free    && md_cmd free -m
    if has_cmd nproc; then
        md_cmd_sh "echo 'CPU cores: '$(nproc)"
    elif [ -f /proc/cpuinfo ]; then
        md_cmd_sh "grep -c processor /proc/cpuinfo | awk '{print \"CPU cores: \" \$1}'"
    fi
    has_cmd vmstat  && md_cmd vmstat 2 5
    has_cmd sar     && md_cmd sar 2 5
    has_cmd ulimit  && md_cmd_sh "ulimit -a"
    [ -f /proc/sys/vm/swappiness ] && md_cmd cat /proc/sys/vm/swappiness
    has_cmd dmesg   && md_cmd_sh "dmesg 2>/dev/null | grep -i scheduler | tail -5"
    has_cmd iostat  && md_cmd iostat -x -k 3 2
    md_block_end
    md_line ""

    md_line "### 系统limits配置"
    md_block_start
    [ -f /etc/security/limits.conf ] && md_cmd cat /etc/security/limits.conf
    [ -f /etc/security/limits.d ] && md_cmd cat /etc/security/limits.d/*.conf
    md_block_end
    md_line ""

    md_line "### PostgreSQL 进程信息"
    md_block_start
    has_cmd ps && md_cmd_sh "ps -ef | grep postgres | grep -v grep | head -20"
    md_block_end
    md_line ""

    md_line "### PostgreSQL 数据目录"
    md_block_start
    md_cmd_sh "echo 'PGDATA: $PGDATA'"
    md_cmd_sh "[ -d '$PGDATA' ] && ls -la '$PGDATA' | head -20"
    md_block_end
    md_line ""

    md_line "### PostgreSQL 配置文件"
    md_block_start
    if [ -f "$PGDATA/postgresql.conf" ]; then
        md_cmd_sh "echo '# postgresql.conf 路径: $PGDATA/postgresql.conf'"
        md_cmd_sh "grep '^\ *[a-z]' '$PGDATA/postgresql.conf' | head -80"
    else
        md_cmd_sh "echo 'postgresql.conf 未找到'"
    fi
    md_block_end
    md_line ""

    md_line "### pg_hba.conf 配置"
    md_block_start
    if [ -f "$PGDATA/pg_hba.conf" ]; then
        md_cmd_sh "echo '# pg_hba.conf 路径: $PGDATA/pg_hba.conf'"
        md_cmd_sh "grep '^\ *[a-z]' '$PGDATA/pg_hba.conf'"
    else
        md_cmd_sh "echo 'pg_hba.conf 未找到'"
    fi
    md_block_end
    md_line ""
}

# ==================== 模块2: PG 基础信息 ====================
collect_pg_info() {
    md_line "## PostgreSQL 基础信息"
    md_line ""

    md_line "### 数据库版本"
    psql_vertical_to_codeblock "SELECT version()"
    md_line ""

    md_line "### 实例唯一标识"
    psql_vertical_to_codeblock "SELECT system_identifier FROM pg_control_system()"
    md_line ""

    md_line "### 数据库列表"
    psql_tsv_to_md_table "SELECT datname AS database_name,
        pg_size_pretty(pg_database_size(oid)) AS size,
        datconnlimit AS conn_limit,
        age(datfrozenxid) AS age,
        2^31 - age(datfrozenxid) AS age_remain
    FROM pg_database
    ORDER BY pg_database_size(oid) DESC"
    md_line ""

    md_line "### 已安装扩展"
    psql_tsv_to_md_table "SELECT d.datname AS database_name,
        e.extname AS extension_name,
        e.extversion AS version
    FROM pg_extension e
    JOIN pg_database d ON true
    WHERE e.extname NOT IN ('pg_catalog', 'information_schema')
    ORDER BY d.datname, e.extname"
    md_line ""

    md_line "### 用户定义的表空间"
    psql_tsv_to_md_table "SELECT spcname AS tablespace_name,
        pg_tablespace_location(oid) AS location,
        pg_size_pretty(pg_tablespace_size(oid)) AS size
    FROM pg_tablespace
    ORDER BY pg_tablespace_size(oid) DESC"
    md_line ""

    md_line "### 用户修改的参数"
    psql_tsv_to_md_table "SELECT name AS parameter,
        setting AS current_value,
        unit,
        boot_val AS default_value,
        source
    FROM pg_settings
    WHERE source NOT IN ('default', 'override')
    ORDER BY name"
    md_line ""

    md_line "### 数据库级定制参数"
    psql_tsv_to_md_table "SELECT d.datname AS database_name,
        r.rolname AS role_name,
        p.setconfig AS settings
    FROM pg_db_role_setting p
    LEFT JOIN pg_database d ON p.setdatabase = d.oid
    LEFT JOIN pg_roles r ON p.setrole = r.oid"
    md_line ""

    md_line "### 对象统计"
    psql_tsv_to_md_table "SELECT '普通表' AS type, COUNT(*) AS cnt
    FROM pg_class WHERE relkind = 'r' AND relnamespace > 11
    UNION ALL
    SELECT '视图', COUNT(*) FROM pg_class WHERE relkind = 'v' AND relnamespace > 11
    UNION ALL
    SELECT '索引', COUNT(*) FROM pg_class WHERE relkind = 'i' AND relnamespace > 11
    UNION ALL
    SELECT '序列', COUNT(*) FROM pg_class WHERE relkind = 'S' AND relnamespace > 11
    UNION ALL
    SELECT '物化视图', COUNT(*) FROM pg_class WHERE relkind = 'm' AND relnamespace > 11
    UNION ALL
    SELECT '触发器', COUNT(*) FROM pg_trigger WHERE tgisinternal = false"
    md_line ""
}

# ==================== 模块3: 空间使用分析 ====================
analyze_space_usage() {
    md_line "## 空间使用分析"
    md_line ""

    md_line "### 表空间大小"
    psql_tsv_to_md_table "SELECT spcname AS tablespace,
        pg_size_pretty(pg_tablespace_size(oid)) AS total_size,
        CASE WHEN pg_tablespace_location(oid) IS NULL
             THEN 'default location' ELSE pg_tablespace_location(oid)
        END AS location
    FROM pg_tablespace
    ORDER BY pg_tablespace_size(oid) DESC"
    md_line ""

    md_line "### 数据库大小排名"
    psql_tsv_to_md_table "SELECT datname AS database_name,
        pg_size_pretty(pg_database_size(oid)) AS size,
        pg_database_size(oid) AS size_bytes
    FROM pg_database
    WHERE datname NOT IN ('template0', 'template1')
    ORDER BY size_bytes DESC"
    md_line ""

    md_line "### TOP 20 大表"
    psql_tsv_to_md_table "SELECT
        n.nspname AS schema_name,
        c.relname AS table_name,
        pg_size_pretty(pg_relation_size(c.oid)) AS table_size,
        pg_relation_size(c.oid) AS size_bytes,
        c.reltuples::bigint AS estimated_rows
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE c.relkind = 'r'
      AND n.nspname NOT IN ('pg_catalog', 'information_schema', 'pg_toast')
    ORDER BY pg_relation_size(c.oid) DESC
    LIMIT 20"
    md_line ""

    md_line "### TOP 20 大索引"
    psql_tsv_to_md_table "SELECT
        n.nspname AS schema_name,
        c.relname AS table_name,
        i.relname AS index_name,
        pg_size_pretty(pg_relation_size(i.oid)) AS index_size,
        pg_relation_size(i.oid) AS size_bytes
    FROM pg_class i
    JOIN pg_namespace n ON n.oid = i.relnamespace
    JOIN pg_index ix ON ix.indexrelid = i.oid
    JOIN pg_class c ON c.oid = ix.indrelid
    WHERE i.relkind = 'i'
      AND n.nspname NOT IN ('pg_catalog', 'information_schema', 'pg_toast')
    ORDER BY pg_relation_size(i.oid) DESC
    LIMIT 20"
    md_line ""

    md_line "### 数据库膨胀率概览"
    psql_tsv_to_md_table "SELECT
        n.nspname AS schema_name,
        c.relname AS table_name,
        pg_size_pretty(pg_relation_size(c.oid)) AS current_size,
        ROUND(100.0 * pg_relation_size(c.oid) /
            NULLIF(pg_total_relation_size(c.oid) - pg_relation_size(c.oid), 0), 2) AS index_to_table_ratio
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE c.relkind = 'r'
      AND n.nspname NOT IN ('pg_catalog', 'information_schema', 'pg_toast')
      AND pg_relation_size(c.oid) > 1024 * 1024
    ORDER BY pg_relation_size(c.oid) DESC
    LIMIT 20"
    md_line ""

    md_line "### 文件系统剩余空间"
    md_block_start
    has_cmd df && md_cmd df -m
    md_block_end
    md_line ""
}

# ==================== 模块4: 连接与会话分析 ====================
analyze_connections() {
    md_line "## 连接与会话分析"
    md_line ""

    md_line "### 当前连接状态"
    psql_tsv_to_md_table "SELECT
        COALESCE(state, 'unknown') AS state,
        COUNT(*) AS connection_count
    FROM pg_stat_activity
    GROUP BY state
    ORDER BY connection_count DESC"
    md_line ""

    md_line "### 连接详情 (活跃前20)"
    psql_tsv_to_md_table "SELECT
        pid,
        usename AS username,
        datname AS database,
        state,
        client_addr,
        application_name,
        EXTRACT(EPOCH FROM (now() - state_change))::int AS seconds_in_state,
        LEFT(REPLACE(query, chr(10), ' '), 100) AS current_query
    FROM pg_stat_activity
    WHERE state IS NOT NULL
    ORDER BY state_change ASC
    LIMIT 20"
    md_line ""

    md_line "### 连接统计"
    psql_tsv_to_md_table "SELECT
        MAX(setting)::int AS max_connections,
        (SELECT COUNT(*) FROM pg_stat_activity) AS current_connections,
        (SELECT setting FROM pg_settings WHERE name = 'superuser_reserved_connections')::int AS reserved_for_superuser,
        MAX(setting)::int - (SELECT COUNT(*) FROM pg_stat_activity) AS available_for_normal
    FROM pg_settings
    WHERE name = 'max_connections'"
    md_line ""

    md_line "### 用户连接数限制"
    psql_tsv_to_md_table "SELECT
        a.rolname AS username,
        a.rolconnlimit AS conn_limit,
        COALESCE(b.connects, 0) AS current_connects
    FROM pg_authid a
    LEFT JOIN (
        SELECT usename, COUNT(*) AS connects
        FROM pg_stat_activity
        GROUP BY usename
    ) b ON a.rolname = b.usename
    WHERE a.rolname NOT IN ('postgres')
    ORDER BY b.connects DESC NULLS LAST"
    md_line ""

    md_line "### 数据库连接限制"
    psql_tsv_to_md_table "SELECT
        a.datname AS database_name,
        a.datconnlimit AS conn_limit,
        COALESCE(b.connects, 0) AS current_connects
    FROM pg_database a
    LEFT JOIN (
        SELECT datname, COUNT(*) AS connects
        FROM pg_stat_activity
        GROUP BY datname
    ) b ON a.datname = b.datname
    WHERE a.datname NOT IN ('template0', 'template1')
    ORDER BY b.connects DESC NULLS LAST"
    md_line ""

    md_line "### 空闲连接"
    psql_tsv_to_md_table "SELECT
        pid,
        usename AS username,
        datname AS database,
        client_addr,
        application_name,
        EXTRACT(EPOCH FROM (now() - state_change))::int AS idle_seconds
    FROM pg_stat_activity
    WHERE state = 'idle'
      AND state_change < now() - interval '5 minutes'
    ORDER BY state_change ASC
    LIMIT 20"
    md_line ""
}

# ==================== 模块5: 性能采样分析 ====================
analyze_performance_samples() {
    md_line "## 性能采样分析"
    local interval=10

    local blks1 hit1 tup1 xact1
    blks1=$(psql_try "SELECT blks_hit + blks_read FROM pg_stat_database WHERE datname = current_database()")
    hit1=$(psql_try "SELECT blks_hit FROM pg_stat_database WHERE datname = current_database()")
    tup1=$(psql_try "SELECT (n_tup_ins + n_tup_upd + n_tup_del) FROM pg_stat_database WHERE datname = current_database()")
    xact1=$(psql_try "SELECT (xact_commit + xact_rollback) FROM pg_stat_database WHERE datname = current_database()")

    sleep_progress "$interval" "采样间隔等待"

    local blks2 hit2 tup2 xact2
    blks2=$(psql_try "SELECT blks_hit + blks_read FROM pg_stat_database WHERE datname = current_database()")
    hit2=$(psql_try "SELECT blks_hit FROM pg_stat_database WHERE datname = current_database()")
    tup2=$(psql_try "SELECT (n_tup_ins + n_tup_upd + n_tup_del) FROM pg_stat_database WHERE datname = current_database()")
    xact2=$(psql_try "SELECT (xact_commit + xact_rollback) FROM pg_stat_database WHERE datname = current_database()")

    local blks_delta hit_delta tup_delta xact_delta hit_ratio
    blks_delta=$(awk -v a="${blks1:-0}" -v b="${blks2:-0}" 'BEGIN{print b-a}')
    hit_delta=$(awk -v a="${hit1:-0}" -v b="${hit2:-0}" 'BEGIN{print b-a}')
    tup_delta=$(awk -v a="${tup1:-0}" -v b="${tup2:-0}" 'BEGIN{print b-a}')
    xact_delta=$(awk -v a="${xact1:-0}" -v b="${xact2:-0}" 'BEGIN{print b-a}')
    hit_ratio=$(awk -v h="${hit_delta:-0}" -v b="${blks_delta:-0}" 'BEGIN{if(b>0){printf "%.4f",h/b}else{print 0}}')

    md_line ""
    md_line "### 采样摘要 (间隔 ${interval}s)"
    md_line "| 指标 | 值 |"
    md_line "| --- | --- |"
    md_line "| Blocks 变化 | ${blks_delta:-0} |"
    md_line "| Buffer Hit Delta | ${hit_delta:-0} |"
    md_line "| Buffer Hit Ratio | ${hit_ratio} |"
    md_line "| Tuple Changes Delta | ${tup_delta:-0} |"
    md_line "| Transaction Delta | ${xact_delta:-0} |"
    md_line ""

    md_line "### 建议"
    md_line "- 缓冲区命中率持续偏低时，考虑增加 shared_buffers 或排查全表扫描。"
    md_line "- 事务变化频繁时，关注 VACUUM 是否及时执行。"
}

# ==================== 模块6: 共享缓冲区与后台写入 ====================
analyze_shmem_bgwriter() {
    md_line "## 共享缓冲区与后台写入"
    md_line ""

    md_line "### 关键参数"
    psql_tsv_to_md_table "SELECT name, setting, unit, short_desc
    FROM pg_settings
    WHERE name IN (
        'shared_buffers', 'effective_cache_size', 'work_mem',
        'maintenance_work_mem', 'temp_buffers', 'max_connections',
        'shared_buffers', 'bgwriter_delay', 'bgwriter_lru_maxpages',
        'bgwriter_lru_multiplier', 'bgwriter_flush_after',
        'checkpoint_completion_target', 'checkpoint_timeout',
        'min_wal_size', 'max_wal_size', 'wal_buffers'
    )
    ORDER BY name"
    md_line ""

    md_line "### 缓冲区统计"
    psql_vertical_to_codeblock "SELECT * FROM pg_stat_bgwriter"
    md_line ""

    md_line "### 数据库级统计"
    psql_tsv_to_md_table "SELECT
        s.datname AS database,
        s.numbackends AS backends,
        s.xact_commit AS commits,
        s.xact_rollback AS rollbacks,
        s.blks_read,
        s.blks_hit,
        ROUND(100.0 * s.blks_hit / NULLIF(s.blks_hit + s.blks_read, 0), 2) AS cache_hit_ratio,
        s.tup_returned, s.tup_fetched, s.tup_inserted, s.tup_updated, s.tup_deleted,
        s.conflicts,
        s.deadlocks,
        s.blk_read_time::int AS read_ms,
        s.blk_write_time::int AS write_ms,
        s.temp_files AS temp_file_count,
        s.temp_bytes AS temp_bytes
    FROM pg_stat_database s
    WHERE s.datname NOT IN ('template0', 'template1')
    ORDER BY s.datname"
    md_line ""

    md_line "### 建议"
    local hit_ratio
    hit_ratio=$(psql_try "SELECT ROUND(100.0 * SUM(blks_hit) / NULLIF(SUM(blks_hit) + SUM(blks_read), 0), 2)
        FROM pg_stat_database WHERE datname = current_database()")
    md_line "- 缓冲区命中率: **${hit_ratio:-N/A}%**；建议保持 > 90%，低于 80% 需排查。"
    md_line "- checkpoint_flush_after 与 bgwriter_flush_after 控制批量刷盘，SSD 可适当调高。"
}

# ==================== 模块7: VACUUM/膨胀分析 ====================
analyze_vacuum_bloat() {
    md_line "## VACUUM 与膨胀分析"
    md_line ""

    md_line "### Autovacuum 配置"
    psql_tsv_to_md_table "SELECT name, setting, short_desc
    FROM pg_settings
    WHERE name IN (
        'autovacuum', 'autovacuum_max_workers', 'autovacuum_naptime',
        'autovacuum_vacuum_threshold', 'autovacuum_vacuum_scale_factor',
        'autovacuum_analyze_threshold', 'autovacuum_analyze_scale_factor',
        'autovacuum_vacuum_cost_delay', 'autovacuum_vacuum_cost_limit',
        'vacuum_cleanup_index_scale_factor'
    )
    ORDER BY name"
    md_line ""

    md_line "### 表膨胀 Top15 (需 VACUUM)"
    psql_tsv_to_md_table "SELECT
        schemaname,
        relname AS table_name,
        n_dead_tup AS dead_tuples,
        n_live_tup AS live_tuples,
        CASE WHEN n_live_tup > 0
             THEN ROUND(100.0 * n_dead_tup / n_live_tup, 2)
             ELSE 0
        END AS dead_ratio_pct,
        last_vacuum,
        last_autovacuum,
        vacuum_count,
        autovacuum_count
    FROM pg_stat_user_tables
    WHERE n_dead_tup > 1000
    ORDER BY n_dead_tup DESC
    LIMIT 15"
    md_line ""

    md_line "### 未及时 VACUUM 的表"
    psql_tsv_to_md_table "SELECT
        schemaname,
        relname AS table_name,
        n_dead_tup,
        last_autovacuum,
        CASE WHEN last_autovacuum IS NULL AND last_vacuum IS NULL
             THEN '从未 VACUUM'
             ELSE ''
        END AS note
    FROM pg_stat_user_tables
    WHERE n_dead_tup > 10000
      AND (last_autovacuum IS NULL OR last_autovacuum < now() - interval '7 days')
      AND (last_vacuum IS NULL OR last_vacuum < now() - interval '7 days')
    ORDER BY n_dead_tup DESC
    LIMIT 10"
    md_line ""

    md_line "### 表膨胀详细分析 (膨胀倍数 Top10)"
    psql_tsv_to_md_table "SELECT
        schemaname,
        relname AS table_name,
        pg_size_pretty(pg_relation_size(relid)) AS table_size,
        ROUND(100.0 * pg_relation_size(relid) /
            NULLIF(pg_total_relation_size(relid) - pg_relation_size(relid), 0), 2) AS bloat_ratio
    FROM pg_stat_user_tables
    WHERE pg_relation_size(relid) > 10 * 1024 * 1024
    ORDER BY bloat_ratio DESC NULLS LAST
    LIMIT 10"
    md_line ""

    md_line "### 索引膨胀 Top10"
    psql_tsv_to_md_table "SELECT
        n.nspname AS schemaname,
        i.relname AS index_name,
        c.relname AS table_name,
        pg_size_pretty(pg_relation_size(i.oid)) AS index_size,
        s.idx_scan,
        s.idx_tup_read,
        s.idx_tup_fetch,
        pg_relation_size(i.oid) / NULLIF(s.idx_scan + 1, 0) AS avg_bytes_per_scan
    FROM pg_stat_user_indexes s
    JOIN pg_class i ON i.oid = s.indexrelid
    JOIN pg_class c ON c.oid = s.relid
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE s.idx_scan < 100
      AND pg_relation_size(i.oid) > 1024 * 1024
      AND n.nspname NOT IN ('pg_catalog', 'information_schema')
    ORDER BY pg_relation_size(i.oid) DESC
    LIMIT 10"
    md_line ""

    md_line "### 建议"
    md_line "- Dead tuples 过多会导致查询变慢，建议调整 autovacuum_vacuum_scale_factor (推荐 0.05-0.1)。"
    md_line "- 大表建议设置单独的 autovacuum_vacuum_cost_delay 或手工定期 VACUUM。"
    md_line "- 未使用索引占用空间且影响写入性能，建议评估后删除。"
}

# ==================== 模块8: 数据库年龄与事务 ====================
analyze_age_transactions() {
    md_line "## 数据库年龄与事务分析"
    md_line ""

    md_line "### 数据库年龄"
    psql_tsv_to_md_table "SELECT
        datname AS database_name,
        age(datfrozenxid) AS current_age,
        2^31 - age(datfrozenxid) AS age_remain,
        CASE WHEN age(datfrozenxid) > 2^30
             THEN '⚠️ 告警: 年龄即将耗尽'
             WHEN age(datfrozenxid) > 2^29
             THEN '⚠️ 警告: 年龄接近上限'
             ELSE '正常'
        END AS status
    FROM pg_database
    WHERE datname NOT IN ('template0', 'template1')
    ORDER BY age(datfrozenxid) DESC"
    md_line ""

    md_line "### 表年龄 Top10"
    psql_tsv_to_md_table "SELECT
        n.nspname AS schemaname,
        c.relname AS table_name,
        c.relkind,
        age(c.relfrozenxid) AS current_age,
        2^31 - age(c.relfrozenxid) AS age_remain,
        GREATEST(s.last_vacuum, s.last_autovacuum) AS last_vacuum_time
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    LEFT JOIN pg_stat_user_tables s ON s.relid = c.oid
    WHERE c.relkind IN ('r', 't', 'm')
      AND n.nspname NOT IN ('pg_catalog', 'information_schema', 'pg_toast')
      AND age(c.relfrozenxid) > 1000000
    ORDER BY age(c.relfrozenxid) DESC
    LIMIT 10"
    md_line ""

    md_line "### 长事务 (运行超30分钟)"
    psql_tsv_to_md_table "SELECT
        pid,
        usename AS username,
        datname AS database,
        state,
        EXTRACT(EPOCH FROM (now() - xact_start))::int / 60 AS xact_minutes,
        EXTRACT(EPOCH FROM (now() - query_start))::int / 60 AS query_minutes,
        LEFT(REPLACE(query, chr(10), ' '), 120) AS query
    FROM pg_stat_activity
    WHERE state NOT IN ('idle')
      AND (backend_xid IS NOT NULL OR backend_xmin IS NOT NULL)
      AND xact_start < now() - interval '30 minutes'
    ORDER BY xact_start"
    md_line ""

    md_line "### 2PC 预提交事务"
    psql_tsv_to_md_table "SELECT
        transaction,
        gid,
        prepared,
        owner,
        database AS db_name,
        EXTRACT(EPOCH FROM (now() - prepared)) / 60 AS prepared_minutes
    FROM pg_prepared_xacts
    ORDER BY prepared"
    md_line ""

    md_line "### 复制槽位 (可能导致 WAL 积压)"
    psql_tsv_to_md_table "SELECT
        slot_name,
        plugin,
        slot_type,
        COALESCE(d.datname, 'N/A') AS database_name,
        active,
        restart_lsn,
        confirmed_flush_lsn,
        CASE WHEN restart_lsn IS NOT NULL AND pg_is_in_recovery() = false
             THEN pg_size_pretty(
                 pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)
             )
             ELSE NULL
        END AS lag_bytes
    FROM pg_replication_slots rs
    LEFT JOIN pg_database d ON rs.database::oid = d.oid"
    md_line ""

    md_line "### 建议"
    md_line "- 数据库年龄接近上限会导致 VACUUM 无法工作，需尽快执行 VACUUM FREEZE。"
    md_line "- 长事务会阻止 VACUUM 清理垃圾，建议杀掉或等待完成。"
    md_line "- 2PC 事务长时间未提交可能导致膨胀，建议检查应用逻辑。"
    md_line "- 复制槽位 lag 过大可能导致 pg_wal 目录膨胀。"
}

# ==================== 模块9: WAL 与归档 ====================
analyze_wal_archiving() {
    md_line "## WAL 与归档分析"
    md_line ""

    md_line "### WAL 配置参数"
    psql_tsv_to_md_table "SELECT name, setting, short_desc
    FROM pg_settings
    WHERE name IN (
        'wal_level', 'max_wal_senders', 'max_replication_slots',
        'wal_keep_size', 'min_wal_size', 'max_wal_size',
        'archive_mode', 'archive_command', 'archive_timeout',
        'wal_compression', 'wal_log_hints', 'wal_init_zero'
    )
    ORDER BY name"
    md_line ""

    md_line "### 归档统计"
    psql_vertical_to_codeblock "SELECT * FROM pg_stat_archiver"
    md_line ""

    md_line "### 未归档 WAL 文件检查"
    md_block_start
    if [ -d "$PGDATA/pg_wal/archive_status" ]; then
        local ready_count
        ready_count=$(find "$PGDATA/pg_wal/archive_status" -name "*.ready" 2>/dev/null | wc -l)
        if [ "$ready_count" -gt 0 ]; then
            md_cmd_sh "echo '⚠️ 发现 $ready_count 个未归档的 WAL 文件:'"
            md_cmd_sh "ls -la '$PGDATA/pg_wal/archive_status/'*.ready 2>/dev/null | head -10"
        else
            md_cmd_sh "echo '✅ 所有 WAL 文件已归档'"
        fi
    else
        md_cmd_sh "echo '归档状态目录不存在: $PGDATA/pg_wal/archive_status'"
    fi
    md_block_end
    md_line ""

    md_line "### 当前 WAL 位置"
    psql_vertical_to_codeblock "SELECT
        pg_current_wal_lsn() AS current_lsn,
        pg_walfile_name(pg_current_wal_lsn()) AS current_wal_file,
        pg_wal_lsn_diff(pg_current_wal_lsn(), '0/0'::pg_lsn) AS bytes_in_wal"
    md_line ""

    md_line "### 流复制状态 (主库)"
    if ! psql_try "SELECT pg_is_in_recovery()" | grep -q "t"; then
        psql_vertical_to_codeblock "SELECT
            client_addr,
            usename,
            application_name,
            state,
            sent_lsn,
            write_lsn,
            flush_lsn,
            replay_lsn,
            pg_wal_lsn_diff(sent_lsn, replay_lsn) AS lag_bytes,
            sync_state
        FROM pg_stat_replication"
    else
        psql_vertical_to_codeblock "SELECT
            pid,
            status,
            receive_start_lsn,
            received_lsn,
            last_msg_send_time,
            last_msg_receipt_time,
            latest_end_lsn,
            slot_name,
            pg_wal_lsn_diff(pg_last_wal_receive_lsn(), pg_last_wal_replay_lsn()) AS replay_lag
        FROM pg_stat_wal_receiver"
    fi
    md_line ""

    md_line "### pg_wal 目录大小"
    md_block_start
    md_cmd_sh "du -sh '$PGDATA/pg_wal' 2>/dev/null || echo '无法访问 pg_wal 目录'"
    md_cmd_sh "ls -la '$PGDATA/pg_wal' 2>/dev/null | tail -10"
    md_block_end
    md_line ""

    md_line "### 建议"
    local archive_mode
    archive_mode=$(pg_setting "archive_mode")
    if [ "$archive_mode" = "off" ]; then
        md_line "- ⚠️ **archive_mode 未开启**，建议开启以支持 Point-in-Time Recovery。"
    fi
    md_line "- 检查点频繁时可调高 max_wal_size，减少 IO 压力。"
    md_line "- 复制延迟过大时检查网络带宽和备库写入性能。"
}

# ==================== 模块10: 锁等待分析 ====================
analyze_locks() {
    md_line "## 锁等待分析"
    md_line ""

    md_line "### 当前锁统计"
    psql_tsv_to_md_table "SELECT
        locktype,
        database::regclass AS database,
        relation::regclass AS relation,
        page, tuple,
        virtualxid, transactionid,
        granted,
        mode,
        COUNT(*) AS lock_count
    FROM pg_locks
    WHERE locktype NOT IN ('virtualxid')
    GROUP BY 1,2,3,4,5,6,7,8,9
    ORDER BY lock_count DESC, granted
    LIMIT 30"
    md_line ""

    md_line "### 等待中的锁"
    psql_tsv_to_md_table "SELECT
        w.pid AS waiting_pid,
        w.locktype AS waiting_locktype,
        COALESCE(w.relation::regclass::text, w.transactionid::text, w.virtualxid) AS waiting_object,
        w.mode AS waiting_mode,
        w.granted AS waiting_granted,
        b.pid AS blocking_pid,
        b.usename AS blocking_user,
        LEFT(REPLACE(b.query, chr(10), ' '), 80) AS blocking_query
    FROM pg_locks w
    JOIN pg_stat_activity b ON b.pid = w.pid
    WHERE NOT w.granted
    ORDER BY w.pid"
    md_line ""

    md_line "### 长时间持锁 (超10秒)"
    psql_tsv_to_md_table "SELECT
        l.pid,
        l.locktype,
        l.mode,
        l.relation::regclass,
        l.granted,
        a.usename,
        a.datname,
        a.query,
        EXTRACT(EPOCH FROM (now() - a.xact_start))::int AS xact_seconds,
        EXTRACT(EPOCH FROM (now() - a.query_start))::int AS query_seconds
    FROM pg_locks l
    JOIN pg_stat_activity a ON l.pid = a.pid
    WHERE l.granted
      AND a.query_start < now() - interval '10 seconds'
    ORDER BY a.query_start"
    md_line ""

    md_line "### 死锁检测"
    psql_tsv_to_md_table "SELECT
        datname,
       SUM(deadlocks)::int AS deadlock_count
    FROM pg_stat_database
    GROUP BY datname
    HAVING SUM(deadlocks) > 0"
    md_line ""

    md_line "### 建议"
    local deadlock_count
    deadlock_count=$(psql_try "SELECT SUM(deadlocks)::int FROM pg_stat_database")
    if is_uint "${deadlock_count:-0}" && [ "${deadlock_count:-0}" -gt 0 ] 2>/dev/null; then
        md_line "- ⚠️ **检测到 ${deadlock_count} 次死锁**，建议检查应用事务逻辑和索引设计。"
    else
        md_line "- 未检测到死锁，但需持续监控锁等待情况。"
    fi
    md_line "- 长时间持锁的查询可能影响并发性能，建议优化。"
}

# ==================== 模块11: 索引分析 ====================
analyze_indexes() {
    md_line "## 索引分析"
    md_line ""

    md_line "### 未使用索引 Top20"
    psql_tsv_to_md_table "SELECT
        n.nspname AS schemaname,
        c.relname AS table_name,
        i.relname AS index_name,
        pg_size_pretty(pg_relation_size(i.oid)) AS index_size,
        s.idx_scan,
        s.idx_tup_read,
        s.idx_tup_fetch
    FROM pg_stat_user_indexes s
    JOIN pg_class i ON i.oid = s.indexrelid
    JOIN pg_class c ON c.oid = s.relid
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE s.idx_scan = 0
      AND pg_relation_size(i.oid) > 65536
      AND i.relname NOT LIKE 'pg_toast_%'
      AND n.nspname NOT IN ('pg_catalog', 'information_schema')
    ORDER BY pg_relation_size(i.oid) DESC
    LIMIT 20"
    md_line ""

    md_line "### 索引使用率偏低 (>10次扫描但占用空间大)"
    psql_tsv_to_md_table "SELECT
        n.nspname AS schemaname,
        c.relname AS table_name,
        i.relname AS index_name,
        pg_size_pretty(pg_relation_size(i.oid)) AS index_size,
        s.idx_scan,
        pg_relation_size(i.oid) / NULLIF(s.idx_scan, 0) AS bytes_per_scan
    FROM pg_stat_user_indexes s
    JOIN pg_class i ON i.oid = s.indexrelid
    JOIN pg_class c ON c.oid = s.relid
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE s.idx_scan BETWEEN 1 AND 100
      AND pg_relation_size(i.oid) > 10 * 1024 * 1024
      AND n.nspname NOT IN ('pg_catalog', 'information_schema')
    ORDER BY pg_relation_size(i.oid) DESC
    LIMIT 10"
    md_line ""

    md_line "### 重复索引"
    psql_tsv_to_md_table "SELECT
        t.relname AS table_name,
        array_agg(DISTINCT i.indexrelid::regclass) AS duplicate_indexes,
        pg_get_indexdef(i.indexrelid) AS index_definition,
        COUNT(*) AS count
    FROM pg_index i
    JOIN pg_class t ON t.oid = i.indrelid
    WHERE i.indisunique = false
      AND i.indisprimary = false
    GROUP BY t.relname, i.indexrelid, pg_get_indexdef(i.indexrelid)
    HAVING COUNT(*) > 1"
    md_line ""

    md_line "### 无效索引"
    psql_tsv_to_md_table "SELECT
        n.nspname AS schemaname,
        c.relname AS table_name,
        i.relname AS invalid_index_name,
        ix.indexrelid::regclass AS invalid_index
    FROM pg_index ix
    JOIN pg_class i ON i.oid = ix.indexrelid
    JOIN pg_class c ON c.oid = ix.indrelid
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE ix.indisvalid = false
      AND n.nspname NOT IN ('pg_catalog', 'information_schema')"
    md_line ""

    md_line "### 索引过多的表 (>5个索引)"
    psql_tsv_to_md_table "SELECT
        n.nspname AS schemaname,
        c.relname AS table_name,
        COUNT(*) AS index_count,
        pg_size_pretty(SUM(pg_relation_size(i.oid))) AS total_index_size,
        pg_size_pretty(pg_relation_size(c.oid)) AS table_size
    FROM pg_stat_user_indexes s
    JOIN pg_class i ON i.oid = s.indexrelid
    JOIN pg_class c ON c.oid = s.relid
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname NOT IN ('pg_catalog', 'information_schema')
    GROUP BY n.nspname, c.relname, c.oid
    HAVING COUNT(*) > 5
    ORDER BY COUNT(*) DESC
    LIMIT 15"
    md_line ""

    md_line "### 建议"
    md_line "- 未使用索引占用存储且影响 DML 性能，建议评估后删除。"
    md_line "- 重复索引应合并或删除，避免维护开销。"
    md_line "- 索引过多会加重表膨胀，建议控制在 5 个以内。"
}

# ==================== 模块12: 用户与权限审计 ====================
analyze_users_privileges() {
    md_line "## 用户与权限审计"
    md_line ""

    md_line "### 用户列表"
    psql_tsv_to_md_table "SELECT
        rolname AS username,
        rolsuper AS is_superuser,
        rolinherit AS inherits,
        rolcreaterole AS can_create_role,
        rolcreatedb AS can_create_db,
        rolcanlogin AS can_login,
        rolreplication AS is_replication,
        rolconnlimit AS conn_limit,
        rolvaliduntil AS valid_until,
        CASE WHEN rolvaliduntil < now() THEN '⚠️ 已过期'
             WHEN rolvaliduntil < now() + interval '30 days' THEN '⚠️ 即将过期'
             ELSE '正常'
        END AS password_status
    FROM pg_roles
    WHERE rolname NOT IN ('pg_read_all_settings', 'pg_read_all_stats',
                          'pg_stat_scan_tables', 'pg_signal_backend')
    ORDER BY rolcanlogin DESC, rolname"
    md_line ""

    md_line "### 超级用户检查"
    psql_tsv_to_md_table "SELECT
        rolname AS superuser_name,
        oid,
        rolvaliduntil
    FROM pg_authid
    WHERE rolsuper = true
    ORDER BY rolname"
    md_line ""

    md_line "### 密码过期检查"
    psql_tsv_to_md_table "SELECT
        rolname AS username,
        rolvaliduntil,
        CASE WHEN rolvaliduntil IS NULL THEN '永不过期'
             WHEN rolvaliduntil < now() THEN '⚠️ 已过期'
             WHEN rolvaliduntil < now() + interval '30 days' THEN '⚠️ 30天内过期'
             ELSE '正常'
        END AS status
    FROM pg_roles
    WHERE rolcanlogin = true
      AND rolname != 'postgres'
    ORDER BY rolvaliduntil"
    md_line ""

    md_line "### public 权限检查 (应禁止)"
    psql_tsv_to_md_table "SELECT
        n.nspname AS schema_name,
        c.relname AS object_name,
        c.relkind AS object_type,
        '非默认权限' AS privilege_type
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    JOIN pg_default_acl d ON d.defaclnamespace = n.oid
    WHERE d.defaclacl::text ~ '.*=.*/.*'
      AND n.nspname NOT IN ('pg_catalog', 'information_schema')"
    md_line ""

    md_line "### 默认权限检查"
    md_block_start
    psql_run -c "SELECT n.nspname, d.defaclnamespace::regnamespace AS schema_name,
        d.defaclobjtype, d.defaclacl
    FROM pg_default_acl d
    JOIN pg_namespace n ON n.oid = d.defaclnamespace
    WHERE n.nspname NOT IN ('pg_catalog', 'information_schema')
    LIMIT 20"
    md_block_end
    md_line ""

    md_line "### 建议"
    md_line "- 建议限制超级用户数量，避免日常应用使用 superuser。"
    md_line "- 建议设置密码过期策略，定期更换密码。"
    md_line "- public schema 权限应谨慎配置，避免非授权访问。"
}

# ==================== 模块13: 安全配置检查 ====================
analyze_security_config() {
    md_line "## 安全配置检查"
    md_line ""

    md_line "### 认证配置 (pg_hba.conf 概要)"
    md_block_start
    if [ -f "$PGDATA/pg_hba.conf" ]; then
        md_cmd_sh "echo '# 认证方式统计:'"
        md_cmd_sh "grep -v '^#' '$PGDATA/pg_hba.conf' | grep -v '^$' | awk '{print \$NF}' | sort | uniq -c | sort -rn"
        md_cmd_sh "echo ''"
        md_cmd_sh "echo '# trust/md5/peer 方法使用情况:'"
        md_cmd_sh "grep -v '^#' '$PGDATA/pg_hba.conf' | grep -v '^$' | grep -E 'trust|md5|peer|scram|gss|ldap|pam|cert' | head -20"
    fi
    md_block_end
    md_line ""

    md_line "### 安全相关参数"
    psql_tsv_to_md_table "SELECT name, setting, short_desc
    FROM pg_settings
    WHERE name IN (
        'ssl', 'ssl_ca_file', 'ssl_cert_file', 'ssl_key_file', 'ssl_ciphers',
        'password_encryption', 'bcrypt_rounds',
        'shared_preload_libraries',
        'log_connections', 'log_disconnections', 'log_duration',
        'log_line_prefix', 'log_statement', 'log_min_duration_statement',
        'log_checkpoints', 'log_lock_waits', 'log_temp_files',
        'row_security', 'enable_row_security'
    )
    ORDER BY name"
    md_line ""

    md_line "### SSL 配置检查"
    local ssl_enabled
    ssl_enabled=$(pg_setting "ssl")
    if [ "$ssl_enabled" = "on" ]; then
        md_line "- ✅ SSL 已启用"
        psql_tsv_to_md_table "SELECT name, setting FROM pg_settings
            WHERE name LIKE 'ssl_%' AND setting != ''"
    else
        md_line "- ⚠️ **SSL 未启用**，建议生产环境开启 SSL 加密。"
    fi
    md_line ""

    md_line "### 密码加密方式"
    local pwd_enc
    pwd_enc=$(pg_setting "password_encryption")
    md_line "| password_encryption | ${pwd_enc:-N/A} |"
    if [ "$pwd_enc" != "scram-sha-256" ]; then
        md_line "- ⚠️ 建议使用 scram-sha-256 加密密码。"
    else
        md_line "- ✅ 密码使用 scram-sha-256 加密。"
    fi
    md_line ""

    md_line "### 建议"
    md_line "- 建议禁止使用 trust 认证，仅本地 unix socket 可考虑 peer。"
    md_line "- 建议开启 log_duration 和 log_min_duration_statement 以便审计。"
    md_line "- 建议开启 log_lock_waits 监控锁等待事件。"
}

# ==================== 模块14: 错误与慢查询日志 ====================
analyze_error_slow_log() {
    md_line "## 错误与慢查询日志分析"
    md_line ""

    md_line "### 日志配置"
    psql_tsv_to_md_table "SELECT name, setting, short_desc
    FROM pg_settings
    WHERE name IN (
        'log_destination', 'logging_collector', 'log_directory',
        'log_filename', 'log_rotation_age', 'log_rotation_size',
        'log_min_messages', 'log_min_error_statement', 'log_min_duration_statement',
        'log_connections', 'log_disconnections', 'log_duration',
        'log_line_prefix', 'log_statement', 'log_temp_files',
        'log_lock_waits', 'log_checkpoints', 'log_autovacuum_min_duration'
    )
    ORDER BY name"
    md_line ""

    md_line "### pg_stat_statements Top 20 (如已安装)"
    if psql_try "SELECT 1 FROM pg_extension WHERE extname='pg_stat_statements'" | grep -q 1; then
        psql_tsv_to_md_table "SELECT
            LEFT(query, 150) AS query,
            calls,
            total_exec_time,
            mean_exec_time,
            max_exec_time,
            rows,
            shared_blks_hit,
            shared_blks_read,
            shared_blks_written
        FROM pg_stat_statements
        ORDER BY total_exec_time DESC
        LIMIT 20"
    else
        md_line "> pg_stat_statements 扩展未安装"
    fi 2>/dev/null || md_line "> pg_stat_statements 未安装或无权限"
    md_line ""

    md_line "### 最近错误日志 (需检查实际日志文件)"
    md_block_start
    if [ -d "$PGDATA/log" ]; then
        md_cmd_sh "echo '# 最近错误日志:'"
        md_cmd_sh "find '$PGDATA/log' -name '*.log' -mtime -7 -exec grep -l 'ERROR\|FATAL\|PANIC' {} \; 2>/dev/null | head -5"
        for logfile in $(find "$PGDATA/log" -name "*.log" -mtime -7 2>/dev/null | head -3); do
            md_cmd_sh "echo '# 文件: $logfile'"
            md_cmd_sh "tail -30 '$logfile' | grep -iE 'error|fatal|panic|warning' | tail -10"
        done
    elif [ -d "$PGDATA/pg_log" ]; then
        md_cmd_sh "echo '# 最近错误日志 (pg_log):'"
        md_cmd_sh "find '$PGDATA/pg_log' -name '*.csv' -mtime -7 -exec grep -h 'ERROR\|FATAL\|PANIC' {} \; 2>/dev/null | tail -20"
    else
        md_cmd_sh "echo '日志目录不存在或无法访问'"
    fi
    md_block_end
    md_line ""

    md_line "### 建议"
    local slow_query_time
    slow_query_time=$(pg_setting "log_min_duration_statement")
    if [ "$slow_query_time" = "-1" ]; then
        md_line "- ⚠️ **慢查询日志未开启**，建议设置 log_min_duration_statement = 1000 (ms)。"
    else
        md_line "- 慢查询阈值: ${slow_query_time}ms"
    fi
    md_line "- 建议定期分析 pg_stat_statements 定位性能瓶颈。"
}

# ==================== 模块15: 备份检查 ====================
analyze_backup() {
    md_line "## 备份策略检查"
    md_line ""

    md_line "### 备份目录检查"
    md_line "| 目录 | 状态 | 说明 |"
    md_line "| --- | --- | --- |"

    local BACKUP_DIRS=("/data/backup" "/backup" "/data/pg-backup" "/opt/backup" "/var/backup" "$HOME/backup")
    local found_backup=0
    for bdir in "${BACKUP_DIRS[@]}"; do
        if [ -d "$bdir" ]; then
            local latest_file latest_time file_count
            latest_file=$(ls -t "$bdir" 2>/dev/null | head -1)
            file_count=$(find "$bdir" -maxdepth 1 -type f 2>/dev/null | wc -l)
            if [ -n "$latest_file" ]; then
                latest_time=$(stat -c "%y" "${bdir}/${latest_file}" 2>/dev/null | cut -d'.' -f1 || echo "未知")
                local file_age
                file_age=$(find "$bdir" -maxdepth 1 -mtime -2 -type f 2>/dev/null | wc -l)
                if [ "${file_age:-0}" -eq 0 ]; then
                    md_line "| ${bdir} | ⚠️ 警告 | 最新: ${latest_file} (${latest_time})，近48h无新备份 |"
                else
                    md_line "| ${bdir} | ✅ 正常 | 最新: ${latest_file} (${latest_time}) |"
                fi
                found_backup=1
            else
                md_line "| ${bdir} | ⚠️ 目录为空 | - |"
            fi
        fi
    done
    [ "$found_backup" -eq 0 ] && md_line "| 未找到备份目录 | ⚠️ 请确认备份策略 | 已检查: ${BACKUP_DIRS[*]} |" || true
    md_line ""

    md_line "### 定时备份任务"
    md_block_start
    local cron_backup
    cron_backup=$(crontab -l 2>/dev/null | grep -iE "(backup|pg_dump|pg_basebackup|wal|archive)" | grep -v "^#" | head -10)
    if [ -n "$cron_backup" ]; then
        md_cmd_sh "echo '# 用户 crontab 中检测到备份任务:'"
        md_cmd_sh "printf '%s\n' '$cron_backup'"
    else
        md_cmd_sh "echo '# crontab 中未检测到备份任务'"
    fi
    md_block_end
    md_line ""

    md_line "### 建议"
    md_line "- 建议每日全量备份 + WAL 归档实现 Point-in-Time Recovery。"
    md_line "- 建议定期测试备份可恢复性。"
    md_line "- 备份文件应异地存储，确保灾难时可恢复。"
}

# ==================== 模块16: 健康检查总结 ====================
analyze_health_summary() {
    md_line "## 健康检查总结"
    md_line ""
    md_line "| 检查项 | 状态 | 说明 |"
    md_line "| --- | --- | --- |"

    # autovacuum
    local autovacuum
    autovacuum=$(pg_setting "autovacuum")
    if [ "$autovacuum" = "on" ]; then
        md_line "| Autovacuum | ✅ 开启 | - |"
    else
        md_line "| Autovacuum | ⚠️ 关闭 | 建议开启 autovacuum |"
    fi

    # archive_mode
    local archive_mode
    archive_mode=$(pg_setting "archive_mode")
    if [ "$archive_mode" = "on" ]; then
        md_line "| 归档模式 | ✅ 开启 | - |"
    else
        md_line "| 归档模式 | ⚠️ 关闭 | 建议开启 archive_mode |"
    fi

    # SSL
    local ssl_enabled
    ssl_enabled=$(pg_setting "ssl")
    if [ "$ssl_enabled" = "on" ]; then
        md_line "| SSL加密 | ✅ 启用 | - |"
    else
        md_line "| SSL加密 | ⚠️ 未启用 | 建议生产环境开启 |"
    fi

    # 密码加密
    local pwd_enc
    pwd_enc=$(pg_setting "password_encryption")
    if [ "$pwd_enc" = "scram-sha-256" ]; then
        md_line "| 密码加密 | ✅ SCRAM-SHA-256 | - |"
    else
        md_line "| 密码加密 | ⚠️ ${pwd_enc:-N/A} | 建议使用 scram-sha-256 |"
    fi

    # 连接数
    local current_conn max_conn
    current_conn=$(psql_try "SELECT COUNT(*) FROM pg_stat_activity")
    max_conn=$(pg_setting "max_connections")
    md_line "| 连接数 | ${current_conn:-0}/${max_conn:-N/A} | - |"

    # 缓冲区命中率
    local hit_ratio
    hit_ratio=$(psql_try "SELECT ROUND(100.0 * SUM(blks_hit) / NULLIF(SUM(blks_hit) + SUM(blks_read), 0), 2)
        FROM pg_stat_database WHERE datname = current_database()")
    if [ -n "$hit_ratio" ] && awk -v h="$hit_ratio" 'BEGIN{exit !(h >= 90)}'; then
        md_line "| Buffer命中率 | ✅ ${hit_ratio}% | - |"
    else
        md_line "| Buffer命中率 | ⚠️ ${hit_ratio:-N/A}% | 建议优化或增加 shared_buffers |"
    fi

    # 死锁
    local deadlock_count
    deadlock_count=$(psql_try "SELECT SUM(deadlocks)::int FROM pg_stat_database")
    if is_uint "${deadlock_count:-0}" && [ "${deadlock_count:-0}" -gt 0 ] 2>/dev/null; then
        md_line "| 死锁次数 | ⚠️ ${deadlock_count} | 需排查业务逻辑 |"
    else
        md_line "| 死锁次数 | ✅ 0 | - |"
    fi

    # 数据库年龄
    local db_age
    db_age=$(psql_try "SELECT age(datfrozenxid) FROM pg_database WHERE datname = current_database()")
    if is_uint "${db_age:-0}" && [ "${db_age:-0}" -gt $((2**30)) ] 2>/dev/null; then
        md_line "| 数据库年龄 | 🔴 危险 | 年龄接近上限，需 VACUUM FREEZE |"
    elif is_uint "${db_age:-0}" && [ "${db_age:-0}" -gt $((2**29)) ] 2>/dev/null; then
        md_line "| 数据库年龄 | ⚠️ 警告 | 建议尽快 VACUUM FREEZE |"
    else
        md_line "| 数据库年龄 | ✅ 正常 | - |"
    fi

    md_line ""
    md_line "> 巡检完成时间: $(date +'%Y-%m-%d %H:%M:%S')"
    md_line ""
    md_line "---"
    md_line ""
    md_line "## 后续建议"
    md_line ""
    md_line "1. **定期巡检**: 建议每周或每日执行一次健康检查"
    md_line "2. **参数调优**: 根据巡检结果调整 PostgreSQL 参数"
    md_line "3. **监控告警**: 配置 Prometheus + pg_monitor 或 zabbix 监控"
    md_line "4. **安全加固**: 启用 SSL、更新密码策略、限制超级用户"
    md_line "5. **备份验证**: 定期测试备份可恢复性"
}

# ==================== 入口: 参数输入 ====================
PGDATA="${1:-$PGDATA}"
PGDATA="${PGDATA:-$HOME/pgdata}"

if [ ! -d "$PGDATA" ]; then
    printf 'ERROR: 数据目录不存在: %s\n' "$PGDATA"
    printf '请提供正确的 PGDATA 路径: %s /path/to/pgdata\n' "$0"
    exit 1
fi

if ! has_cmd psql; then
    printf 'ERROR: psql 命令未找到，请确保 PostgreSQL 客户端已安装\n'
    exit 1
fi

PSQL_BIN="$(command -v psql)"

# ==================== 初始化 ====================
qctime=$(date +'%Y-%m-%d_%H-%M-%S')
filepath="/var/tmp/"
mkdir -p "$filepath" 2>/dev/null || filepath="$HOME"
LOG_FILE="${filepath}pg_health_check_${qctime}.log"
REPORT_FILE="${filepath}pg_health_check_${qctime}.md"

printf 'PostgreSQL Check Start: %s\n' "$(date)" > "$LOG_FILE"

# ==================== 连接测试 ====================
if ! psql_run -c "SELECT 1" >/dev/null 2>&1; then
    printf 'ERROR: PostgreSQL 连接失败，请检查环境变量 PGDATA 或提供正确的路径\n'
    printf '当前 PGDATA: %s\n' "$PGDATA"
    printf '日志: %s\n' "$LOG_FILE"
    exit 1
fi

# ==================== 获取 PG 版本 ====================
PGVER=$(psql_run -c "SELECT version()" | head -1)

# ==================== 报告头 ====================
{
printf '# PostgreSQL 巡检报告\n\n'
printf '| 项目 | 值 |\n'
printf '| --- | --- |\n'
printf '| 生成时间 | %s |\n' "$(date +'%Y-%m-%d %H:%M:%S')"
printf '| 数据目录 | %s |\n' "$PGDATA"
printf '| PG版本 | %s |\n' "$PGVER"
printf '| 检查脚本 | pg_health_check.sh v1.0 |\n'
printf '\n'
} >> "$REPORT_FILE"

printf '========================================\n'
printf ' PostgreSQL 巡检开始: %s\n' "$(date +'%Y-%m-%d %H:%M:%S')"
printf ' PGDATA: %s\n' "$PGDATA"
printf ' 报告: %s\n' "$REPORT_FILE"
printf ' 日志: %s\n' "$LOG_FILE"
printf '========================================\n'

# ==================== 执行各模块 ====================
run_module "采集系统信息"                collect_sys_info
run_module "采集PostgreSQL基础信息"       collect_pg_info
run_module "分析空间使用"                analyze_space_usage
run_module "分析连接与会话"               analyze_connections
run_module "性能采样分析"                analyze_performance_samples
run_module "分析共享缓冲区与BGWriter"     analyze_shmem_bgwriter
run_module "分析VACUUM与膨胀"            analyze_vacuum_bloat
run_module "分析数据库年龄与事务"         analyze_age_transactions
run_module "分析WAL与归档"               analyze_wal_archiving
run_module "分析锁等待"                  analyze_locks
run_module "分析索引"                    analyze_indexes
run_module "用户与权限审计"              analyze_users_privileges
run_module "安全配置检查"                analyze_security_config
run_module "错误与慢查询日志"            analyze_error_slow_log
run_module "备份策略检查"                analyze_backup
run_module "健康检查总结"                analyze_health_summary

# ==================== 清理与收尾 ====================
printf '\n========================================\n'
printf ' 巡检完成.\n'
printf ' 报告文件: %s\n' "$REPORT_FILE"
printf ' 报告大小: %s\n' "$(du -h "$REPORT_FILE" 2>/dev/null | awk '{print $1}' || echo '未知')"
printf ' 日志文件: %s\n' "$LOG_FILE"
printf '========================================\n'
