/* Asks PostgreSQL's own parser, libpg_query, whether a text only reads, as dbui's classify does before it uses a cursor. The parser gives its
   tree as JSON: a node is an object with one key, its type, which starts with a capital letter; a field's name never does. */
#include "sl_pgparse.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    char *message, *funcname, *filename;
    int lineno, cursorpos;
    char *context;
} PgQueryError;

typedef struct {
    char *parse_tree, *stderr_buffer;
    PgQueryError *error;
} PgQueryParseResult;

PgQueryParseResult pg_query_parse(const char *input);
void pg_query_free_parse_result(PgQueryParseResult result);
void pg_query_exit(void);

typedef struct {
    const char *at;
    int depth;
    int statements;
    bool select; /* the first statement is a SELECT, counting VALUES, TABLE and WITH ... SELECT */
    bool reads; /* nothing so far has said otherwise */
    bool broken;
    char (*names)[64]; /* a call's name as it's read: its schema, if it has one, then the name itself */
} Walk;

/* Built-in functions that only compute, so a SELECT that calls them still only reads. dbui's list: anything else, it can't vouch for. */
static const char *const KNOWN[] = {
    "count", "sum", "avg", "min", "max", "array_agg", "string_agg", "jsonb_agg", "json_agg", "jsonb_object_agg", "json_object_agg", "bool_and", "bool_or", "every", "stddev",
    "stddev_pop", "stddev_samp", "variance", "var_pop", "var_samp", "percentile_cont", "percentile_disc", "mode", "corr", "covar_pop", "covar_samp", "bit_and", "bit_or",
    "row_number", "rank", "dense_rank", "percent_rank", "cume_dist", "ntile", "lag", "lead", "first_value", "last_value", "nth_value",
    "now", "clock_timestamp", "statement_timestamp", "transaction_timestamp", "timeofday", "date_trunc", "date_part", "date_bin", "age", "make_date", "make_time",
    "make_timestamp", "make_timestamptz", "make_interval", "to_timestamp", "to_date", "to_char", "to_number", "justify_days", "justify_hours", "justify_interval", "isfinite",
    "lower", "upper", "initcap", "length", "char_length", "character_length", "octet_length", "bit_length", "concat", "concat_ws", "format", "left", "right", "lpad", "rpad",
    "ltrim", "rtrim", "btrim", "replace", "repeat", "reverse", "split_part", "strpos", "starts_with", "substr", "translate", "ascii", "chr", "md5", "sha256", "encode", "decode",
    "quote_ident", "quote_literal", "quote_nullable", "regexp_replace", "regexp_match", "regexp_matches", "regexp_split_to_array", "regexp_split_to_table", "regexp_like",
    "regexp_count", "string_to_array", "array_to_string", "unnest", "array_length", "array_position", "array_positions", "array_append", "array_prepend", "array_cat",
    "array_remove", "array_replace", "cardinality", "array_dims", "array_lower", "array_upper", "generate_series", "generate_subscripts",
    "abs", "ceil", "ceiling", "floor", "round", "trunc", "mod", "power", "sqrt", "cbrt", "exp", "ln", "log", "log10", "sign", "pi", "random", "greatest", "least", "div",
    "width_bucket", "gcd", "lcm", "scale",
    "jsonb_build_object", "json_build_object", "jsonb_build_array", "json_build_array", "to_jsonb", "to_json", "row_to_json", "jsonb_extract_path", "jsonb_extract_path_text",
    "json_extract_path", "json_extract_path_text", "jsonb_array_elements", "jsonb_array_elements_text", "json_array_elements", "json_array_elements_text", "jsonb_each",
    "jsonb_each_text", "json_each", "json_each_text", "jsonb_object_keys", "json_object_keys", "jsonb_typeof", "json_typeof", "jsonb_array_length", "json_array_length",
    "jsonb_set", "jsonb_insert", "jsonb_strip_nulls", "jsonb_pretty", "jsonb_path_query", "jsonb_path_query_array", "jsonb_path_query_first", "jsonb_path_exists",
    "jsonb_path_match", "jsonb_to_record", "jsonb_to_recordset", "json_to_record", "json_to_recordset",
    "coalesce", "nullif", "gen_random_uuid", "uuid_extract_timestamp", "uuid_extract_version", "current_database", "current_schema", "current_schemas", "current_setting",
    "version", "pg_backend_pid", "inet_server_addr", "pg_postmaster_start_time",
    "pg_size_pretty", "pg_total_relation_size", "pg_relation_size", "pg_table_size", "pg_indexes_size", "pg_database_size", "pg_column_size", "pg_typeof", "pg_get_indexdef",
    "pg_get_viewdef", "pg_get_functiondef", "pg_get_constraintdef", "pg_get_expr", "pg_get_userbyid", "pg_blocking_pids", "has_table_privilege", "has_schema_privilege",
    "has_database_privilege", "obj_description", "col_description", "format_type", "to_regclass", "pg_is_in_recovery", "pg_last_xact_replay_timestamp", "pg_current_wal_lsn",
    "pg_wal_lsn_diff", "pg_stat_get_live_tuples", "pg_stat_get_dead_tuples",
};

static bool vouched_for(const char *schema, const char *name, const char *format) {
    /* What the parser makes of SQL's own syntax, such as EXTRACT, SUBSTRING ... FROM and AT TIME ZONE, only computes. */
    if (strcmp(schema, "pg_catalog") == 0 && strcmp(format, "COERCE_SQL_SYNTAX") == 0) return true;
    if (schema[0] && strcmp(schema, "pg_catalog") != 0) return false;
    char lower[64];
    size_t n = 0;
    for (; name[n] && n + 1 < sizeof lower; n++) lower[n] = name[n] >= 'A' && name[n] <= 'Z' ? (char)(name[n] + 32) : name[n];
    lower[n] = 0;
    for (size_t i = 0; i < sizeof KNOWN / sizeof KNOWN[0]; i++) {
        if (strcmp(KNOWN[i], lower) == 0) return true;
    }
    return false;
}

static void skip_space(Walk *w) {
    while (*w->at == ' ' || *w->at == '\n' || *w->at == '\t' || *w->at == '\r') w->at++;
}

/* As much of a string as fits, which is enough for any name this looks at. */
static void read_string(Walk *w, char *out, size_t size) {
    size_t n = 0;
    if (*w->at != '"') {
        w->broken = true;
        return;
    }
    w->at++;
    while (*w->at && *w->at != '"') {
        char c = *w->at++;
        if (c == '\\' && *w->at) c = *w->at++;
        if (n + 1 < size) out[n++] = c;
    }
    if (*w->at != '"') {
        w->broken = true;
        return;
    }
    w->at++;
    if (size) out[n] = 0;
}

static void walk_value(Walk *w);

static void walk_object(Walk *w, const char *node) {
    bool call = node && strcmp(node, "FuncCall") == 0;
    bool select = node && strcmp(node, "SelectStmt") == 0;
    char names[2][64] = {"", ""}, format[32] = "";
    w->at++;
    w->depth++;
    skip_space(w);
    while (!w->broken && *w->at != '}') {
        char key[64];
        read_string(w, key, sizeof key);
        skip_space(w);
        if (w->broken || *w->at != ':') {
            w->broken = true;
            return;
        }
        w->at++;
        skip_space(w);
        if (key[0] >= 'A' && key[0] <= 'Z' && *w->at == '{') {
            /* Inside `{"stmts": [{"stmt": {...}}]}`, each is a statement. */
            if (w->depth == 3 && ++w->statements == 1) w->select = strcmp(key, "SelectStmt") == 0;
            if (strcmp(key, "InsertStmt") == 0 || strcmp(key, "UpdateStmt") == 0 || strcmp(key, "DeleteStmt") == 0 || strcmp(key, "MergeStmt") == 0) w->reads = false;
            walk_object(w, key);
        } else if (call && strcmp(key, "funcname") == 0) {
            w->names = names;
            walk_value(w);
            w->names = NULL;
        } else if (call && strcmp(key, "funcformat") == 0) {
            read_string(w, format, sizeof format);
        } else if (w->names && strcmp(key, "sval") == 0) {
            memcpy(w->names[0], w->names[1], sizeof w->names[0]);
            read_string(w, w->names[1], sizeof w->names[1]);
        } else {
            if (select && (strcmp(key, "intoClause") == 0 || strcmp(key, "lockingClause") == 0)) w->reads = false;
            walk_value(w);
        }
        skip_space(w);
        if (*w->at == ',') {
            w->at++;
            skip_space(w);
        } else if (*w->at != '}') {
            w->broken = true;
        }
    }
    if (w->broken) return;
    w->at++;
    w->depth--;
    if (call && !vouched_for(names[0], names[1], format)) w->reads = false;
}

static void walk_value(Walk *w) {
    skip_space(w);
    if (*w->at == '{') {
        walk_object(w, NULL);
    } else if (*w->at == '[') {
        w->at++;
        skip_space(w);
        while (!w->broken && *w->at != ']') {
            walk_value(w);
            skip_space(w);
            if (*w->at == ',') w->at++;
            else if (*w->at != ']') w->broken = true;
        }
        if (!w->broken) w->at++;
    } else if (*w->at == '"') {
        read_string(w, NULL, 0);
    } else {
        while (*w->at && !strchr(",}] \n\t\r", *w->at)) w->at++;
    }
}

static _Thread_local bool parsed;

/* The parser keeps its memory for the next time, until the program ends. */
static void finish(void) {
    if (!parsed) return;
    parsed = false;
    pg_query_exit();
}

/* Parses the text as a C string. A NUL in it doesn't parse; the server would refuse it too. */
static bool parse(const SlString *sql, PgQueryParseResult *result) {
    if (memchr(sql->bytes, 0, (size_t)sql->len)) return false;
    char *text = malloc((size_t)sql->len + 1);
    if (!text) return false;
    memcpy(text, sql->bytes, (size_t)sql->len);
    text[sql->len] = 0;
    *result = pg_query_parse(text);
    if (!parsed) {
        parsed = true;
        sl_at_end(finish);
    }
    free(text);
    return true;
}

bool sl_pgparse_parses(const SlString *sql) {
    PgQueryParseResult result;
    if (!parse(sql, &result)) return false;
    bool answer = !result.error;
    pg_query_free_parse_result(result);
    return answer;
}

bool sl_pgparse_is_read_only_select(const SlString *sql) {
    PgQueryParseResult result;
    if (!parse(sql, &result)) return false;
    bool answer = false;
    if (!result.error && result.parse_tree) {
        Walk w = {.at = result.parse_tree, .reads = true};
        walk_value(&w);
        answer = !w.broken && w.statements == 1 && w.select && w.reads;
    }
    pg_query_free_parse_result(result);
    return answer;
}

/* Why the last text `sl_pgparse_tree` was given didn't parse, on this thread: the parser's message, and the byte it points at, or -1. */
static _Thread_local char last_message[256];
static _Thread_local int64_t last_offset = -1;

/* The parser's tree as JSON, or empty if it doesn't parse, and then the error says why. */
SlString *sl_pgparse_tree(const SlString *sql) {
    PgQueryParseResult result;
    last_message[0] = 0;
    last_offset = -1;
    if (!parse(sql, &result)) {
        snprintf(last_message, sizeof last_message, "a statement can't have a zero byte in it");
        return sl_string_copy("", 0);
    }
    SlString *out;
    if (result.error) {
        snprintf(last_message, sizeof last_message, "%s", result.error->message ? result.error->message : "it doesn't parse");
        /* The parser counts characters from 1; this returns bytes. */
        int chars = result.error->cursorpos;
        if (chars > 0) {
            int64_t at = 0;
            for (int n = 1; n < chars && at < sql->len; n++) {
                at++;
                while (at < sql->len && ((unsigned char)sql->bytes[at] & 0xC0) == 0x80) at++;
            }
            last_offset = at;
        }
        out = sl_string_copy("", 0);
    } else {
        const char *tree = result.parse_tree ? result.parse_tree : "{}";
        out = sl_string_copy(tree, (int64_t)strlen(tree));
    }
    pg_query_free_parse_result(result);
    return out;
}

SlString *sl_pgparse_error_message(void) { return sl_string_copy_valid(last_message, (int64_t)strlen(last_message)); } /* the buffer can cut a character in two */
int64_t sl_pgparse_error_offset(void) { return last_offset; }
