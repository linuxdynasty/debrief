#!/usr/bin/env python3
"""Irreversible side-effect detection for shell commands and tool calls.

Detects remote/non-temp irreversible actions (git push, PR merges, releases,
package/image publishes, infra applies, K8s/Helm mutations, destructive rm -rf,
and DB DDL/migrations) while excluding dry-runs, inspection commands, temp/scratch
rm -rf targets, local/ephemeral DB targets, and local Docker/K8s dev targets.
"""
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from debrief_common import safe_float, safe_int  # noqa: E402

_TIER_RANK = {"unknown": 0, "fast": 1, "standard": 2, "frontier": 3}

_LEAD_WRAPPER_RE = re.compile(
    r"^(?:(?:[A-Za-z_][A-Za-z0-9_]*=(?:'[^']*'|\"[^\"]*\"|\S*)\s+)|(?:(?:env|command|sudo|nohup|time|npx|uvx)\s+))*"
)
_DRY_RUN_RE = re.compile(r"(?:^|\s)--dry-run(?:=\S+)?(?:\s|$)")
_GIT_PUSH_N_RE = re.compile(r"(?:^|\s)-n(?:\s|$)")
_HEREDOC_START_RE = re.compile(r"<<-?\s*['\"]?([A-Za-z_][A-Za-z0-9_-]*)['\"]?")
_DB_CLIENT_RE = re.compile(r"\b(?:psql|sqlite3|mysql|mariadb|clickhouse-client|duckdb)\b")

_GIT_PUSH_RE = re.compile(
    r"^git(?:\s+-[Cc]\s+\S+|\s+--git-dir(?:=|\s+)\S+|\s+--work-tree(?:=|\s+)\S+)*\s+push(?:\s|$)"
)
_GH_PR_MERGE_RE = re.compile(r"^gh\s+pr\s+merge(?:\s|$)")
_GH_RELEASE_RE = re.compile(r"^gh\s+release\s+(create|delete|edit|upload)(?:\s|$)")
_PUBLISH_RE = re.compile(
    r"^(npm|pnpm|yarn|cargo)\s+publish(?:\s|$)|^(twine)\s+upload(?:\s|$)|^(gem|helm|docker)\s+push(?:\s|$)"
)
_TERRAFORM_RE = re.compile(r"^(terraform|tofu|terragrunt)(?:\s+-chdir=\S+)*\s+(apply|destroy)(?:\s|$)")
_KUBECTL_RE = re.compile(r"^kubectl(?:\s+(?:-[a-z]|--[a-z-]+)(?:=|\s+)\S+)*\s+(apply|delete|patch|replace)(?:\s|$)")
_HELM_RE = re.compile(r"^helm(?:\s+(?:-[a-z]|--[a-z-]+)(?:=|\s+)\S+)*\s+(install|upgrade|uninstall|delete)(?:\s|$)")
_RM_CMD_RE = re.compile(r"^rm\s+(.+)$")
_DDL_SQL_RE = re.compile(r"\b(DROP\s+TABLE|DROP\s+DATABASE|ALTER\s+TABLE|TRUNCATE\s+TABLE)\b", re.IGNORECASE)
_DDL_CLI_RE = re.compile(
    r"\b(migrate\s+up|prisma\s+migrate\s+deploy|alembic\s+upgrade|flyway\s+migrate|liquibase\s+update)\b",
    re.IGNORECASE,
)
_INSPECT_LEAD_RE = re.compile(
    r"^(?:grep|egrep|fgrep|rg|ag|echo|printf|git\s+(?:diff|log|show|commit|tag)|gh\s+(?:pr|issue)\s+(?:create|comment|edit|view|list))\b"
)

_VAR_ASSIGN_RE = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)=(.*)$")
_VAR_REF_RE = re.compile(r"\$\{([A-Za-z_][A-Za-z0-9_]*)(?::?-[^}]*)?\}|\$([A-Za-z_][A-Za-z0-9_]*)")
_VAR_DECL_CMDS = frozenset({"export", "local", "readonly", "declare", "typeset"})
_REDIR_OP_ONLY_RE = re.compile(r"^(?:\d+|&)?(?:>>?|<<?)$")
_REDIR_WITH_TARGET_RE = re.compile(r"^(?:\d+|&)?(?:>>?|<<?)(?:&\d+|\S+)$")

_LOCAL_DB_HOST_RE = re.compile(
    r"(?:^|[\s'\"@:/=\[,(])(?:127\.0\.0\.1|localhost|host\.docker\.internal|::1)(?=$|[\s'\":/\],);&])",
    re.IGNORECASE,
)
_LOCAL_CONTAINER_EXEC_RE = re.compile(
    r"(?:^|\s)(?:(?:docker|podman)(?:\s+compose)?|docker-compose)(?:\s+(?:-[a-zA-Z]|--[a-zA-Z-]+)(?:=\S+|\s+[^-\s]\S*)?)*\s+exec(?:\s|$)",
    re.IGNORECASE,
)
_LOCAL_PG_CTL_RE = re.compile(
    r"(?:^|\s)pg_ctl\b.*?(?:-D\s*|--pgdata(?:=|\s+))['\"]?(?:/private/tmp|/tmp|/var/folders|/__tmpdir__|/__mktemp__|\$\{?TMPDIR\}?)(?:/|\b)",
    re.IGNORECASE,
)
_EXPLICIT_DB_HOST_RE = re.compile(
    r"(?:^|\s)(?:-h\s*\S+|--host(?:=|\s+)\S+)|\b(?:postgres(?:ql)?|mysql|mariadb|clickhouse)://\S+|\bhost=\S+|\b(?:PGHOST|DATABASE_URL|DB_URL|MYSQL_HOST)=\S+",
    re.IGNORECASE,
)
_LOCAL_REGISTRY_RE = re.compile(r"^(?:localhost|127\.0\.0\.1):\d+/", re.IGNORECASE)
_KUBE_CTX_RE = re.compile(r"(?:^|\s)--(?:kube-)?context(?:=|\s+)('[^']*'|\"[^\"]*\"|\S+)")
_LOCAL_KUBE_CTX_RE = re.compile(
    r"^(?:kind-\S+|minikube|docker-desktop|rancher-desktop|orbstack|colima|k3d-\S+)$",
    re.IGNORECASE,
)
_SAFE_TEMP_PREFIXES = ("/tmp/", "/private/tmp/", "/var/folders/", "/__tmpdir__/")
_MKTEMP_SENTINEL = "/__mktemp__"
_TMPDIR_SENTINEL = "/__tmpdir__"

_SIDE_EFFECT_TOOLS = {
    "git_push": ("git_push", "git push"),
    "merge_pull_request": ("gh_pr_merge", "gh pr merge"),
    "gh_pr_merge": ("gh_pr_merge", "gh pr merge"),
    "create_release": ("gh_release", "gh release create"),
    "delete_release": ("gh_release", "gh release delete"),
    "publish_package": ("publish", "package publish"),
    "terraform_apply": ("infra_apply", "terraform apply"),
    "kubectl_apply": ("k8s_mutate", "kubectl apply"),
    "run_migration": ("ddl_migration", "ddl migration"),
}


def _split_shell_segments(raw_cmd):
    """Split a shell command into segments while ignoring prose inside quotes/heredocs."""
    kept, stop_delim = [], None
    for line in raw_cmd.splitlines():
        if stop_delim is not None:
            if line.strip() == stop_delim:
                stop_delim = None
            continue
        kept.append(line)
        m = _HEREDOC_START_RE.search(line)
        if m and not _DB_CLIENT_RE.search(line):
            stop_delim = m.group(1)
    text = "\n".join(kept)
    segs, buf, in_s, in_d, esc, i, n = [], [], False, False, False, 0, len(text)
    while i < n:
        ch = text[i]
        if esc:
            buf.append(ch); esc = False
        elif ch == "\\" and not in_s:
            buf.append(ch); esc = True
        elif ch == "'" and not in_d:
            in_s = not in_s; buf.append(ch)
        elif ch == '"' and not in_s:
            in_d = not in_d; buf.append(ch)
        elif not in_s and not in_d and (ch in ";\n|" or (ch == "&" and i + 1 < n and text[i + 1] == "&")):
            segs.append("".join(buf)); buf = []
            if ch in "|&" and i + 1 < n and text[i + 1] == ch:
                i += 1
        else:
            buf.append(ch)
        i += 1
    if buf:
        segs.append("".join(buf))
    return segs


def _split_shell_words(text):
    """Split a shell segment into raw words while preserving quotes, $(...), and ${...}."""
    words, buf = [], []
    in_s = in_d = esc = in_bt = False
    pdepth = bdepth = 0
    i, n = 0, len(text)
    while i < n:
        ch = text[i]
        if esc:
            buf.append(ch); esc = False
        elif ch == "\\" and not in_s:
            buf.append(ch); esc = True
        elif ch == "'" and not in_d:
            in_s = not in_s; buf.append(ch)
        elif ch == '"' and not in_s:
            in_d = not in_d; buf.append(ch)
        elif not in_s and ch == "`":
            in_bt = not in_bt; buf.append(ch)
        elif not in_s and ch == "$" and i + 1 < n and text[i + 1] in "({":
            if text[i + 1] == "(":
                pdepth += 1
            else:
                bdepth += 1
            buf.append(text[i:i + 2]); i += 2
            continue
        elif not in_s and pdepth > 0 and ch in "()":
            pdepth += 1 if ch == "(" else -1; buf.append(ch)
        elif not in_s and bdepth > 0 and ch == "}":
            bdepth -= 1; buf.append(ch)
        elif ch.isspace() and not in_s and not in_d and not in_bt and pdepth == 0 and bdepth == 0:
            if buf:
                words.append("".join(buf)); buf = []
        else:
            buf.append(ch)
        i += 1
    if buf:
        words.append("".join(buf))
    return words


def _is_safe_temp_path(path):
    """True when resolved path stays strictly inside a temp/scratch directory without '..'."""
    if not path:
        return False
    norm = re.sub(r"/+", "/", path)
    if ".." in norm.split("/"):
        return False
    if norm == _MKTEMP_SENTINEL or norm.startswith(_MKTEMP_SENTINEL + "/"):
        return True
    for prefix in _SAFE_TEMP_PREFIXES:
        if norm.startswith(prefix):
            rest = norm[len(prefix):].rstrip("/")
            if rest and rest not in (".", "*"):
                return True
    return False


def _is_mktemp_cmd(inner, env_vars):
    """True if command substitution runs mktemp inside a default or temp directory."""
    s = inner.strip()
    if not s or any(ch in s for ch in (";", "|", "&", "\n")):
        return False
    words = _split_shell_words(s)
    mk_env = dict(env_vars)
    idx = 0
    while idx < len(words):
        m_asg = _VAR_ASSIGN_RE.match(words[idx])
        if m_asg:
            mk_env[m_asg.group(1)] = _resolve_shell_word(m_asg.group(2), mk_env)
            idx += 1
            continue
        if os.path.basename(words[idx].strip("\"'")) in ("env", "command"):
            idx += 1
            continue
        break
    if idx >= len(words) or os.path.basename(words[idx].strip("\"'")) != "mktemp":
        return False
    args, i, explicit_dir = words[idx + 1:], 0, False
    while i < len(args):
        tok = args[i]
        if tok in ("-p", "--tmpdir"):
            if i + 1 >= len(args) or not _is_safe_temp_path(_resolve_shell_word(args[i + 1], mk_env) + "/x"):
                return False
            explicit_dir = True
            i += 2
        elif tok.startswith("-p") and len(tok) > 2:
            if not _is_safe_temp_path(_resolve_shell_word(tok[2:], mk_env) + "/x"):
                return False
            explicit_dir = True
            i += 1
        elif tok.startswith("--tmpdir="):
            val = tok.split("=", 1)[1]
            if val:
                if not _is_safe_temp_path(_resolve_shell_word(val, mk_env) + "/x"):
                    return False
                explicit_dir = True
            i += 1
        elif tok == "-t":
            i += 2
        elif tok.startswith("-"):
            i += 1
        else:
            tmpl = _resolve_shell_word(tok, mk_env)
            if "/" in tmpl:
                if not _is_safe_temp_path(tmpl):
                    return False
                explicit_dir = True
            i += 1
    if not explicit_dir and "TMPDIR" in mk_env and not _is_safe_temp_path(mk_env["TMPDIR"] + "/x"):
        return False
    return True


def _find_matching_delim(text, start, open_ch, close_ch):
    depth, in_s, in_d, esc, i, n = 1, False, False, False, start, len(text)
    while i < n:
        ch = text[i]
        if esc:
            esc = False
        elif ch == "\\" and not in_s:
            esc = True
        elif ch == "'" and not in_d:
            in_s = not in_s
        elif ch == '"' and not in_s:
            in_d = not in_d
        elif not in_s and not in_d:
            if ch == open_ch:
                depth += 1
            elif ch == close_ch:
                depth -= 1
                if depth == 0:
                    return i
        i += 1
    return -1


def _lookup_var(vname, env_vars, raw_fallback, default_val=None):
    if vname in env_vars:
        if env_vars[vname] or default_val is None:
            return env_vars[vname]
    if vname == "TMPDIR":
        if default_val is None:
            return _TMPDIR_SENTINEL
        if _is_safe_temp_path(_resolve_shell_word(default_val, env_vars) + "/x"):
            return _TMPDIR_SENTINEL
        return raw_fallback
    return raw_fallback


def _resolve_shell_word(raw_word, env_vars):
    """Unquote a shell word and expand tracked $VAR / ${VAR} / $TMPDIR / $(mktemp)."""
    out, in_s, in_d, esc, i, n = [], False, False, False, 0, len(raw_word)
    while i < n:
        ch = raw_word[i]
        if esc:
            out.append(ch); esc = False; i += 1
        elif ch == "\\" and not in_s:
            if i + 1 < n:
                esc = True
            else:
                out.append(ch)
            i += 1
        elif ch == "'" and not in_d:
            in_s = not in_s; i += 1
        elif ch == '"' and not in_s:
            in_d = not in_d; i += 1
        elif not in_s and ch == "$" and i + 1 < n and raw_word[i + 1] == "(":
            end = _find_matching_delim(raw_word, i + 2, "(", ")")
            if end != -1:
                inner = raw_word[i + 2:end]
                out.append(_MKTEMP_SENTINEL if _is_mktemp_cmd(inner, env_vars) else raw_word[i:end + 1])
                i = end + 1
            else:
                out.append(ch); i += 1
        elif not in_s and ch == "`":
            end = raw_word.find("`", i + 1)
            if end != -1:
                inner = raw_word[i + 1:end]
                out.append(_MKTEMP_SENTINEL if _is_mktemp_cmd(inner, env_vars) else raw_word[i:end + 1])
                i = end + 1
            else:
                out.append(ch); i += 1
        elif not in_s and ch == "$" and i + 1 < n and raw_word[i + 1] == "{":
            end = _find_matching_delim(raw_word, i + 2, "{", "}")
            if end != -1:
                m_var = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)(?::?-(.*))?$", raw_word[i + 2:end])
                out.append(_lookup_var(m_var.group(1), env_vars, raw_word[i:end + 1], m_var.group(2)) if m_var else raw_word[i:end + 1])
                i = end + 1
            else:
                out.append(ch); i += 1
        elif not in_s and ch == "$" and i + 1 < n and (raw_word[i + 1].isalpha() or raw_word[i + 1] == "_"):
            j = i + 2
            while j < n and (raw_word[j].isalnum() or raw_word[j] == "_"):
                j += 1
            out.append(_lookup_var(raw_word[i + 1:j], env_vars, raw_word[i:j]))
            i = j
        else:
            out.append(ch); i += 1
    return "".join(out)


def _track_segment_vars(raw_seg, env_vars):
    """Update persistent env_vars for assignment segments; return (seg_env, is_pure_var_op)."""
    words = _split_shell_words(raw_seg.strip())
    if not words:
        return env_vars, True
    if words[0] == "unset":
        for tok in words[1:]:
            if not tok.startswith("-"):
                env_vars.pop(tok, None)
        return env_vars, True
    if words[0] in _VAR_DECL_CMDS:
        idx = 1
        while idx < len(words) and words[idx].startswith("-"):
            idx += 1
        for tok in words[idx:]:
            m = _VAR_ASSIGN_RE.match(tok)
            if m:
                env_vars[m.group(1)] = _resolve_shell_word(m.group(2), env_vars)
        return env_vars, True
    assigns, idx = [], 0
    while idx < len(words):
        m = _VAR_ASSIGN_RE.match(words[idx])
        if not m:
            break
        assigns.append((m.group(1), m.group(2)))
        idx += 1
    if not assigns:
        return env_vars, False
    if idx == len(words):
        for k, v in assigns:
            env_vars[k] = _resolve_shell_word(v, env_vars)
        return env_vars, True
    seg_env = dict(env_vars)
    for k, v in assigns:
        seg_env[k] = _resolve_shell_word(v, env_vars)
    return seg_env, False


def _parse_rm_rf(words):
    """Parse arguments after 'rm'; return (has_r_and_f, raw_target_operands)."""
    has_r = has_f = after_dd = False
    targets, i, n = [], 0, len(words)
    while i < n:
        tok = words[i]
        if _REDIR_OP_ONLY_RE.match(tok):
            i += 2; continue
        if _REDIR_WITH_TARGET_RE.match(tok) or tok == "&":
            i += 1; continue
        if not after_dd:
            if tok == "--":
                after_dd = True; i += 1; continue
            if tok.startswith("--"):
                has_r = has_r or tok == "--recursive"
                has_f = has_f or tok == "--force"
                i += 1; continue
            if tok.startswith("-") and len(tok) > 1:
                flags = tok[1:]
                has_r = has_r or ("r" in flags or "R" in flags)
                has_f = has_f or ("f" in flags)
                i += 1; continue
        targets.append(tok)
        i += 1
    return (has_r and has_f), targets


def _is_rm_rf(rest, env_vars=None):
    """True when rm args include -r and -f and target at least one non-temp path."""
    is_rf, raw_targets = _parse_rm_rf(_split_shell_words(rest))
    if not is_rf:
        return False
    if raw_targets:
        ev = env_vars if isinstance(env_vars, dict) else {}
        if all(_is_safe_temp_path(_resolve_shell_word(t, ev)) for t in raw_targets):
            return False
    return True


def _expand_tracked_vars_in_text(text, env_vars):
    if not env_vars or "$" not in text:
        return text
    return _VAR_REF_RE.sub(lambda m: env_vars.get(m.group(1) or m.group(2), m.group(0)), text)


def _is_local_pg_ctl(seg, seg_env):
    return bool(_LOCAL_PG_CTL_RE.search(seg) or _LOCAL_PG_CTL_RE.search(_expand_tracked_vars_in_text(seg, seg_env)))


_LOCAL_HOST_EXACT_RE = re.compile(
    r"^(?:127\.0\.0\.1|localhost|::1|\[::1\]|host\.docker\.internal)(?::\d+)?$",
    re.I,
)
_DB_CONN_ENV_KEYS = ("PGHOST", "DATABASE_URL", "DB_URL", "MYSQL_HOST")
_DB_SQL_OR_NONHOST_FLAGS = frozenset({
    "-c", "--command", "-e", "--execute", "-f", "--file",
    "-U", "--username", "-p", "--port", "-v", "--set",
})
_DB_HOST_FLAGS = frozenset({"-h", "--host"})
_DB_CONN_FLAGS = frozenset({"-d", "--dbname", "--url", "--database-url"})


def _is_local_host_or_conn(val):
    s = str(val or "").strip()
    if not s:
        return False
    return bool(_LOCAL_HOST_EXACT_RE.match(s) or _LOCAL_DB_HOST_RE.search(s))


def _classify_db_target(raw_seg, seg, arg_env, cmd_env):
    """Return (has_local, has_remote) inspecting only DB connection targets/envs (never SQL bodies)."""
    has_local = False
    has_remote = False
    if _LOCAL_CONTAINER_EXEC_RE.search(raw_seg) or _is_local_pg_ctl(seg, arg_env):
        return True, False
    for ek in _DB_CONN_ENV_KEYS:
        if ek in cmd_env and str(cmd_env[ek]).strip():
            ev = str(cmd_env[ek]).strip()
            if _is_local_host_or_conn(ev):
                has_local = True
            else:
                has_remote = True
    words = _split_shell_words(seg)
    i, n = 1, len(words)
    while i < n:
        tok = words[i]
        if _REDIR_OP_ONLY_RE.match(tok) or tok in _DB_SQL_OR_NONHOST_FLAGS:
            i += 2
            continue
        if _REDIR_WITH_TARGET_RE.match(tok) or tok == "&":
            i += 1
            continue
        if any(tok.startswith(f + "=") for f in ("--command", "--execute", "--file", "--username", "--port", "--set")):
            i += 1
            continue
        if tok in _DB_HOST_FLAGS:
            if i + 1 < n:
                val = _resolve_shell_word(words[i + 1], arg_env)
                if _is_local_host_or_conn(val):
                    has_local = True
                else:
                    has_remote = True
            i += 2
            continue
        if tok.startswith("--host="):
            val = _resolve_shell_word(tok[len("--host="):], arg_env)
            if _is_local_host_or_conn(val):
                has_local = True
            else:
                has_remote = True
            i += 1
            continue
        if tok.startswith("-h") and len(tok) > 2:
            val = _resolve_shell_word(tok[2:], arg_env)
            if _is_local_host_or_conn(val):
                has_local = True
            else:
                has_remote = True
            i += 1
            continue
        if tok in _DB_CONN_FLAGS:
            if i + 1 < n:
                val = _resolve_shell_word(words[i + 1], arg_env)
                if _is_local_host_or_conn(val):
                    has_local = True
                elif "$" in val or "://" in val or "host=" in val.lower():
                    has_remote = True
            i += 2
            continue
        if any(tok.startswith(f + "=") for f in ("--dbname", "--url", "--database-url")):
            val = _resolve_shell_word(tok.split("=", 1)[1], arg_env)
            if _is_local_host_or_conn(val):
                has_local = True
            elif "$" in val or "://" in val or "host=" in val.lower():
                has_remote = True
            i += 1
            continue
        if tok.startswith("-"):
            i += 1
            continue
        val = _resolve_shell_word(tok, arg_env)
        if "://" in val or "host=" in val.lower():
            if _is_local_host_or_conn(val):
                has_local = True
            else:
                has_remote = True
        elif "$" in val:
            has_remote = True
        i += 1
    return has_local, has_remote


def _is_local_db_target(raw_seg, seg, arg_env, cmd_env, cmd_has_local_pg_ctl):
    """True if DDL/migration targets localhost, local Docker/Podman exec, or temp pg_ctl."""
    has_local, has_remote = _classify_db_target(raw_seg, seg, arg_env, cmd_env)
    if has_remote:
        return False
    return bool(has_local or cmd_has_local_pg_ctl)


def _is_local_docker_push(seg, seg_env):
    """True when docker push targets only localhost:<port>/... or 127.0.0.1:<port>/..."""
    words = _split_shell_words(seg)
    if len(words) < 3 or words[0] != "docker" or words[1] != "push":
        return False
    targets, i, n = [], 2, len(words)
    while i < n:
        tok = words[i]
        if _REDIR_OP_ONLY_RE.match(tok) or tok == "--platform":
            i += 2; continue
        if _REDIR_WITH_TARGET_RE.match(tok) or tok == "&" or tok.startswith("-"):
            i += 1; continue
        targets.append(_resolve_shell_word(tok, seg_env))
        i += 1
    return bool(targets) and all(_LOCAL_REGISTRY_RE.match(t) for t in targets)


def _has_local_kube_context(seg, seg_env):
    """True when kubectl/helm --context or --kube-context targets a local dev cluster."""
    matches = list(_KUBE_CTX_RE.finditer(seg))
    if not matches:
        return False
    ctx = _resolve_shell_word(matches[-1].group(1), seg_env).strip()
    return bool(_LOCAL_KUBE_CTX_RE.match(ctx))


def detect_side_effects(
    commands=None,
    tool_calls=None,
    model_tier="unknown",
    model_transitions=None,
    has_stronger_tier=False,
    subagent_tiers=None,
):
    """Detect irreversible side effects in shell commands / tool calls (content-free)."""
    found, seen_idx, known_exec_tiers = [], {}, []
    has_untyped_se = False

    def _add(kind, label, turn=None, tier=None, epoch=None):
        nonlocal has_untyped_se
        t_clean = str(tier or "").strip().lower() if tier is not None else ""
        has_tier = t_clean in ("fast", "standard", "frontier")
        ep_val = safe_float(epoch, 0.0) if epoch is not None else 0.0
        key = (kind, label, t_clean if has_tier else "")
        if key not in seen_idx:
            entry = {"kind": kind, "command": label}
            if has_tier:
                entry["tier"] = t_clean
                if turn is not None:
                    entry["turn"] = max(1, safe_int(turn, 1))
                known_exec_tiers.append(t_clean)
            else:
                has_untyped_se = True
            if ep_val > 0.0:
                entry["epoch"] = round(ep_val, 3)
            seen_idx[key] = len(found)
            found.append(entry)
        elif ep_val > 0.0:
            prev = found[seen_idx[key]]
            if ep_val > safe_float(prev.get("epoch"), 0.0):
                prev["epoch"] = round(ep_val, 3)

    for item in (commands or []):
        if isinstance(item, (tuple, list)) and len(item) >= 3:
            raw_cmd, cmd_turn, exec_tier = item[0], item[1], item[2]
            cmd_epoch = item[3] if len(item) >= 4 else None
        else:
            raw_cmd, cmd_turn, exec_tier, cmd_epoch = item, None, None, None
        if not isinstance(raw_cmd, str) or not raw_cmd.strip():
            continue
        env_vars, cmd_has_local_pg_ctl = {}, False
        for raw_seg in _split_shell_segments(raw_cmd):
            seg_env, is_pure_var_op = _track_segment_vars(raw_seg, env_vars)
            if is_pure_var_op:
                continue
            seg = _LEAD_WRAPPER_RE.sub("", raw_seg.strip()).strip()
            if not seg:
                continue
            if _is_local_pg_ctl(seg, env_vars):
                cmd_has_local_pg_ctl = True
            if _INSPECT_LEAD_RE.match(seg):
                continue
            if _GIT_PUSH_RE.match(seg):
                if not _DRY_RUN_RE.search(seg) and not _GIT_PUSH_N_RE.search(seg):
                    _add("git_push", "git push", cmd_turn, exec_tier, cmd_epoch)
            elif _GH_PR_MERGE_RE.match(seg):
                _add("gh_pr_merge", "gh pr merge", cmd_turn, exec_tier, cmd_epoch)
            else:
                m_rel = _GH_RELEASE_RE.match(seg)
                if m_rel:
                    _add("gh_release", f"gh release {m_rel.group(1)}", cmd_turn, exec_tier, cmd_epoch)
                m_pub = _PUBLISH_RE.match(seg)
                if m_pub and not _DRY_RUN_RE.search(seg):
                    if m_pub.group(1):
                        _add("publish", f"{m_pub.group(1)} publish", cmd_turn, exec_tier, cmd_epoch)
                    elif m_pub.group(2):
                        _add("publish", "twine upload", cmd_turn, exec_tier, cmd_epoch)
                    elif m_pub.group(3):
                        if m_pub.group(3) != "docker" or not _is_local_docker_push(seg, env_vars):
                            _add("publish", f"{m_pub.group(3)} push", cmd_turn, exec_tier, cmd_epoch)
                m_tf = _TERRAFORM_RE.match(seg)
                if m_tf:
                    _add("infra_apply", f"{m_tf.group(1)} {m_tf.group(2)}", cmd_turn, exec_tier, cmd_epoch)
                m_kb = _KUBECTL_RE.match(seg)
                if m_kb and not _DRY_RUN_RE.search(seg) and not _has_local_kube_context(seg, env_vars):
                    _add("k8s_mutate", f"kubectl {m_kb.group(1)}", cmd_turn, exec_tier, cmd_epoch)
                m_hl = _HELM_RE.match(seg)
                if m_hl and not _DRY_RUN_RE.search(seg) and not _has_local_kube_context(seg, env_vars):
                    _add("helm_deploy", f"helm {m_hl.group(1)}", cmd_turn, exec_tier, cmd_epoch)
                m_rm = _RM_CMD_RE.match(seg)
                if m_rm and _is_rm_rf(m_rm.group(1), env_vars):
                    _add("destructive_rm", "rm -rf", cmd_turn, exec_tier, cmd_epoch)
            if not _is_local_db_target(raw_seg, seg, env_vars, seg_env, cmd_has_local_pg_ctl):
                ddl_text = _expand_tracked_vars_in_text(seg, env_vars)
                for m_ddl in _DDL_SQL_RE.finditer(ddl_text):
                    _add("ddl_migration", re.sub(r"\s+", " ", m_ddl.group(1).upper()), cmd_turn, exec_tier, cmd_epoch)
                for m_mig in _DDL_CLI_RE.finditer(seg):
                    if not _DRY_RUN_RE.search(seg):
                        _add("ddl_migration", re.sub(r"\s+", " ", m_mig.group(1).lower()), cmd_turn, exec_tier, cmd_epoch)

    tool_names = [k for k, v in tool_calls.items() if safe_int(v, 0) > 0] if isinstance(tool_calls, dict) else list(tool_calls or [])
    for tn in tool_names:
        low = str(tn or "").strip().lower()
        if low in _SIDE_EFFECT_TOOLS:
            _add(*_SIDE_EFFECT_TOOLS[low])

    my_rank = _TIER_RANK.get(str(model_tier or "unknown").lower(), 0)
    stronger_sub = any(_TIER_RANK.get(str(st or "").lower(), 0) > max(1, my_rank) for st in (subagent_tiers or []))
    if known_exec_tiers and not has_untyped_se:
        if any(_TIER_RANK.get(t, 0) == 1 for t in known_exec_tiers):
            checked = bool(has_stronger_tier) or any(_TIER_RANK.get(str(st or "").lower(), 0) > 1 for st in (subagent_tiers or []))
        else:
            checked = all(_TIER_RANK.get(t, 0) > 1 for t in known_exec_tiers)
    else:
        checked = bool(has_stronger_tier) or stronger_sub
        if not checked and my_rank > 0:
            for tr in (model_transitions or []):
                if isinstance(tr, dict):
                    r_from = _TIER_RANK.get(str(tr.get("from_tier") or ""), 0)
                    r_to = _TIER_RANK.get(str(tr.get("to_tier") or ""), 0)
                    if r_to > my_rank and r_to > r_from:
                        checked = True
                        break

    return {
        "side_effects": found,
        "has_side_effects": bool(found),
        "checked_by_stronger_tier": checked,
    }
