# Lemurs JSONL helper. Bash 3.2 callers invoke this through awk.

function json_string(raw,    out,i,c,n,h) {
  out = ""
  for (i = 1; i <= length(raw); i++) {
    c = substr(raw, i, 1)
    if (c == "\\") {
      i++
      n = substr(raw, i, 1)
      if (n == "n") out = out "\\n"
      else if (n == "r") out = out "\\r"
      else if (n == "t") out = out "\\t"
      else if (n == "\\") out = out "\\\\"
      else if (n == "b") out = out "\b"
      else if (n == "f") out = out "\f"
      else if (n == "u") {
        h = substr(raw, i + 1, 4)
        i += 4
        if (h == "2014") out = out "-"
        else if (h == "2013") out = out "-"
        else if (h == "2026") out = out "..."
        else if (h == "00e9" || h == "00E9") out = out "é"
        else if (h == "03bb" || h == "03BB") out = out "λ"
        else if (h == "2603") out = out "☃"
        else out = out "\\\\u" h
      } else {
        out = out n
      }
    } else {
      out = out c
    }
  }
  return out
}

function json_get_string(line, key,    pattern,start,i,c,esc,raw) {
  pattern = "\"" key "\"[[:space:]]*:[[:space:]]*\""
  if (!match(line, pattern)) return ""
  start = RSTART + RLENGTH
  raw = ""
  esc = 0
  for (i = start; i <= length(line); i++) {
    c = substr(line, i, 1)
    if (esc) {
      raw = raw "\\" c
      esc = 0
    } else if (c == "\\") {
      esc = 1
    } else if (c == "\"") {
      return json_string(raw)
    } else {
      raw = raw c
    }
  }
  return ""
}

function json_get_number(line, key,    pattern,value) {
  pattern = "\"" key "\"[[:space:]]*:[[:space:]]*[0-9]+"
  if (!match(line, pattern)) return ""
  value = substr(line, RSTART, RLENGTH)
  sub(/^.*:[[:space:]]*/, "", value)
  return value
}

# unquoted is used only for provider metadata, never for assistant text.
function json_top_string(line, key, unquoted,    i,c,esc,in_string,depth,start,raw) {
  depth = 0
  in_string = 0
  esc = 0
  for (i = 1; i <= length(line); i++) {
    c = substr(line, i, 1)
    if (in_string) {
      if (esc) {
        esc = 0
      } else if (c == "\\") {
        esc = 1
      } else if (c == "\"") {
        in_string = 0
      }
    } else if (c == "\"") {
      if (depth == 1 && substr(line, i + 1, length(key)) == key && substr(line, i + length(key) + 1, 1) == "\"") {
        i += length(key) + 2
        while (i <= length(line) && substr(line, i, 1) ~ /[[:space:]]/) i++
        if (substr(line, i, 1) != ":") continue
        i++
        while (i <= length(line) && substr(line, i, 1) ~ /[[:space:]]/) i++
        if (unquoted) {
          raw = substr(line, i)
          sub(/[[:space:],}].*$/, "", raw)
          if (unquoted == 2 && raw ~ /^(0|[1-9][0-9]*)(\.[0-9]+)?$/) return raw
          if (unquoted != 2 && raw ~ /^(true|false|null|0|[1-9][0-9]*)$/) return raw
          return ""
        }
        if (substr(line, i, 1) != "\"") continue
        start = i + 1
        raw = ""
        esc = 0
        for (i = start; i <= length(line); i++) {
          c = substr(line, i, 1)
          if (esc) {
            raw = raw "\\" c
            esc = 0
          } else if (c == "\\") {
            esc = 1
          } else if (c == "\"") {
            return json_string(raw)
          } else {
            raw = raw c
          }
        }
        return ""
      }
      in_string = 1
    } else if (c == "{") {
      depth++
    } else if (c == "}") {
      depth--
    }
  }
  return ""
}

function json_after_object(line, key,    pattern,start,depth,i,c,esc,in_string) {
  pattern = "\"" key "\"[[:space:]]*:[[:space:]]*\\{"
  if (!match(line, pattern)) return ""
  start = RSTART + RLENGTH - 1
  depth = 0
  esc = 0
  in_string = 0
  for (i = start; i <= length(line); i++) {
    c = substr(line, i, 1)
    if (in_string) {
      if (esc) esc = 0
      else if (c == "\\") esc = 1
      else if (c == "\"") in_string = 0
    } else if (c == "\"") {
      in_string = 1
    } else if (c == "{") {
      depth++
    } else if (c == "}") {
      depth--
      if (depth == 0) return substr(line, start, i - start + 1)
    }
  }
  return ""
}

function json_after_array(line, key,    pattern,start,depth,i,c,esc,in_string) {
  pattern = "\"" key "\"[[:space:]]*:[[:space:]]*\\["
  if (!match(line, pattern)) return ""
  start = RSTART + RLENGTH - 1
  depth = 0
  esc = 0
  in_string = 0
  for (i = start; i <= length(line); i++) {
    c = substr(line, i, 1)
    if (in_string) {
      if (esc) esc = 0
      else if (c == "\\") esc = 1
      else if (c == "\"") in_string = 0
    } else if (c == "\"") {
      in_string = 1
    } else if (c == "[") {
      depth++
    } else if (c == "]") {
      depth--
      if (depth == 0) return substr(line, start, i - start + 1)
    }
  }
  return ""
}

function balanced_value(line, start, open_char, close_char,    depth,i,c,esc,in_string) {
  depth = 0
  esc = 0
  in_string = 0
  for (i = start; i <= length(line); i++) {
    c = substr(line, i, 1)
    if (in_string) {
      if (esc) esc = 0
      else if (c == "\\") esc = 1
      else if (c == "\"") in_string = 0
    } else if (c == "\"") {
      in_string = 1
    } else if (c == open_char) {
      depth++
    } else if (c == close_char) {
      depth--
      if (depth == 0) return substr(line, start, i - start + 1)
    }
  }
  return ""
}

function json_top_object(line, key,    i,c,esc,in_string,depth,start) {
  depth = 0
  in_string = 0
  esc = 0
  for (i = 1; i <= length(line); i++) {
    c = substr(line, i, 1)
    if (in_string) {
      if (esc) esc = 0
      else if (c == "\\") esc = 1
      else if (c == "\"") in_string = 0
    } else if (c == "\"") {
      if (depth == 1 && substr(line, i + 1, length(key)) == key && substr(line, i + length(key) + 1, 1) == "\"") {
        i += length(key) + 2
        while (i <= length(line) && substr(line, i, 1) ~ /[[:space:]]/) i++
        if (substr(line, i, 1) != ":") continue
        i++
        while (i <= length(line) && substr(line, i, 1) ~ /[[:space:]]/) i++
        if (substr(line, i, 1) != "{") continue
        start = i
        return balanced_value(line, start, "{", "}")
      }
      in_string = 1
    } else if (c == "{") {
      depth++
    } else if (c == "}") {
      depth--
    }
  }
  return ""
}

function json_balanced(line,    i,c,esc,in_string,object_depth,array_depth) {
  object_depth = 0
  array_depth = 0
  esc = 0
  in_string = 0
  for (i = 1; i <= length(line); i++) {
    c = substr(line, i, 1)
    if (in_string) {
      if (esc) esc = 0
      else if (c == "\\") esc = 1
      else if (c == "\"") in_string = 0
    } else if (c == "\"") {
      in_string = 1
    } else if (c == "{") {
      object_depth++
    } else if (c == "}") {
      object_depth--
      if (object_depth < 0) return 0
    } else if (c == "[") {
      array_depth++
    } else if (c == "]") {
      array_depth--
      if (array_depth < 0) return 0
    }
  }
  return !in_string && object_depth == 0 && array_depth == 0
}

function item_text_value(item,    value,content) {
  value = json_get_string(item, "text")
  if (value == "") value = json_get_string(item, "message")
  if (value == "") value = json_get_string(item, "content")
  if (value == "") value = json_get_string(item, "result")
  if (value == "") {
    content = json_after_array(item, "content")
    if (content != "") {
      value = json_get_string(content, "text")
      if (value == "") value = json_get_string(content, "content")
    }
  }
  return value
}

function emit_text(kind, value) {
  if (value != "") {
    gsub(/\r/, "", value)
    printf "%s\t%s\n", kind, value
    fflush()
  }
}

# Keep diagnostic labels on one line and never retain conversation content.
function metadata_label(value) {
  return value ~ /^[A-Za-z0-9_.:-]+$/ ? value : "unavailable"
}

function compact_number(metadata, key,    value) {
  value = json_top_string(metadata, key, key == "duration_ms" ? 2 : 1)
  return value ~ /^[0-9]+(\.[0-9]+)?$/ ? "; " key ": " value : ""
}

function has_role_contract(value) {
  return value ~ /(^|\\n|\n)LEMURS_OUTCOME:[[:space:]]*(done|blocked|retry)(\\n|\n|$)/
}

function quota_timestamp(info, key,    value) {
  value = json_top_string(info, key, 1)
  # Only numeric Unix seconds are trustworthy; do not guess human reset times.
  if (value ~ /^[0-9]+$/ && length(value) <= 12 && value + 0 <= 253402300739)
    return value
  return ""
}

function codex_quota(info,    code,message) {
  code = tolower(json_top_string(info, "code"))
  if (code == "") code = tolower(json_top_string(info, "codex_error_info"))
  if (code == "") code = tolower(json_top_string(info, "type"))
  message = tolower(json_top_string(info, "message"))
  if (code ~ /^(usage_limit_reached|usage_limit_exceeded|usagelimitexceeded|rate_limit_exceeded)$/) return 1
  if (code != "" && code != "error" && code != "turn.failed") return 0
  return message ~ /^(you.ve hit your usage limit|you have reached your usage limit|usage limit (reached|exceeded)|rate limit reached)/
}

{
  if (raw_fallback) {
    # Legacy plain-text contracts remain readable; compaction bodies never do.
    if (json_top_string($0, "type") != "system" || json_top_string($0, "subtype") != "compact_boundary") print
    next
  }
  if ($0 ~ /^[[:space:]]*\{[[:space:]]*"type"[[:space:]]*:[[:space:]]*"user"[[:space:]]*,/) next
  aggregated_output = index($0, "\"aggregated_output\"")
  if (aggregated_output > 0) {
    command_event = substr($0, 1, aggregated_output - 1)
    if (command_event ~ /^[[:space:]]*\{[[:space:]]*"type"[[:space:]]*:[[:space:]]*"item\.(started|completed)"[[:space:]]*,[[:space:]]*"item"[[:space:]]*:[[:space:]]*\{/ &&
        command_event ~ /"type"[[:space:]]*:[[:space:]]*"command_execution"/) {
      command_text = json_get_string(command_event, "command")
      if (command_text != "") {
        emit_text("tool", command_text)
        next
      }
    }
  }
  if ($0 !~ /^[[:space:]]*\{/ || !json_balanced($0)) {
    quota_pending = 0
    quota_reset = ""
    printf "malformed\tline %d\n", NR
    fflush()
    next
  }
  type = json_top_string($0, "type")
  subtype = json_top_string($0, "subtype")
  event = json_top_string($0, "event")
  item = json_top_object($0, "item")
  message = json_top_object($0, "message")
  item_type = json_get_string(item, "type")
  item_status = json_get_string(item, "status")
  item_error = json_after_object(item, "error")
  usage = json_top_object($0, "usage")
  error = json_top_object($0, "error")

  if (type == "result") emit_text("session_end", "result")
  if (type == "thread.started") emit_text("session", json_top_string($0, "thread_id"))
  if (type == "system" && json_top_string($0, "parent_tool_use_id") != "") next
  if (type == "system" && subtype == "init") claude_session = metadata_label(json_top_string($0, "session_id"))
  if (type == "system" && subtype == "compact_boundary") {
    compact_session = metadata_label(json_top_string($0, "session_id"))
    if (compact_session == "unavailable") compact_session = claude_session
    if (compact_session == "") compact_session = "unavailable"
    compact_id = metadata_label(json_top_string($0, "uuid"))
    if (compact_id != "unavailable" && compact_seen[compact_session SUBSEP compact_id]++) next
    compact_metadata = json_top_object($0, "compact_metadata")
    compact_clock = "date -u +%Y-%m-%dT%H:%M:%SZ"
    compact_time = "unavailable"
    compact_clock | getline compact_time
    close(compact_clock)
    compact_detail = compact_time "; provider: claude; session: " compact_session "; event: " compact_id
    compact_trigger = metadata_label(json_top_string(compact_metadata, "trigger"))
    if (compact_trigger != "unavailable") compact_detail = compact_detail "; trigger: " compact_trigger
    compact_detail = compact_detail compact_number(compact_metadata, "pre_tokens") compact_number(compact_metadata, "post_tokens") compact_number(compact_metadata, "duration_ms")
    emit_text("compaction", compact_detail)
    next
  }

  text = json_top_string($0, "text")
  if (text == "") text = json_top_string($0, "message")
  if (text == "") text = json_top_string($0, "content")
  if (text == "") text = json_top_string($0, "result")
  if (text == "") text = json_top_string($0, "final_response")
  if (text == "" && message != "") text = item_text_value(message)
  if (text == "" && error != "") text = json_get_string(error, "message")
  if (text == "" && error != "") text = json_get_string(error, "text")

  provider_failure = (type == "error" || type == "turn.failed" ||
                      (type == "assistant" && json_top_string($0, "error") != "") ||
                      (type == "result" && (json_top_string($0, "is_error", 1) == "true" || subtype ~ /^error/)))
  if (provider_failure) {
    diagnostic = text
    if (diagnostic == "") diagnostic = $0
    emit_text("provider_error", diagnostic)
    provider_failed = 1
    if ((type == "assistant" && json_top_string($0, "error") == "invalid_request" && index(text, "Prompt is too long")) ||
        ((type == "error" || type == "turn.failed") &&
         (json_top_string(error, "code") ~ /^(context_length_exceeded|input_too_large)$/ ||
          json_top_string($0, "code") ~ /^(context_length_exceeded|input_too_large)$/)))
      emit_text("context_limit", diagnostic)
  }

  if (type == "rate_limit_event") {
    limit_info = json_top_object($0, "rate_limit_info")
    if (json_top_string(limit_info, "status") == "rejected") {
      quota_pending = 1
      quota_reset = quota_timestamp(limit_info, "resetsAt")
    }
  }
  if (type == "assistant" && json_top_string($0, "error") != "") {
    quota_pending = (json_top_string($0, "error") == "rate_limit")
    if (!quota_pending) quota_reset = ""
  }
  if (type == "error" || type == "turn.failed") {
    provider_error = error
    if (provider_error == "") provider_error = $0
    quota_pending = codex_quota(provider_error)
    if (quota_pending) {
      reset = quota_timestamp(provider_error, "resets_at")
      if (reset == "") reset = quota_timestamp(provider_error, "reset_at")
      if (reset != "") quota_reset = reset
    } else quota_reset = ""
  }
  if ((type == "turn.completed" && json_top_string($0, "status") != "failed") ||
      ((type == "result" || type == "final") &&
       (subtype == "success" || json_top_string($0, "status") == "success") &&
       json_top_string($0, "is_error", 1) != "true")) {
    quota_pending = 0
    quota_reset = ""
    # Earlier errors, such as reconnect notices, did not end the turn.
    if (provider_failed) emit_text("provider_recovered", "completed")
    provider_failed = 0
  }

  if (!provider_failure && (type == "assistant" || type == "assistant_message" || type == "agent_message" || type == "message")) {
    if (!has_role_contract(text)) emit_text("narration", text)
    emit_text("final", text)
    message_content = json_after_array(message, "content")
    if (json_get_string(message_content, "type") == "tool_use") {
      tool_text = json_get_string(message_content, "command")
      if (tool_text == "") tool_text = json_get_string(message_content, "name")
      emit_text("tool", tool_text)
    }
  }
  if (type == "item.completed" && (item_type == "agent_message" || item_type == "assistant_message" || item_type == "message")) {
    item_text = item_text_value(item)
    if (!has_role_contract(item_text)) emit_text("narration", item_text)
    emit_text("final", item_text)
  }
  if (type == "tool_start" || type == "tool_use" || type == "exec.start" || event == "tool_start") emit_text("tool", text)
  if (type == "tool_result" || type == "tool_completion" || type == "exec.complete" || event == "tool_completion") emit_text("tool", text)
  if ((type == "item.started" || type == "item.completed") && (item_type == "command_execution" || item_type == "file_change" || item_type == "tool_call" || item_type == "function_call" || item_type == "mcp_tool_call" || item_type == "web_search" || item_type == "exec_command" || item_type == "apply_patch")) {
    item_text = ""
    if (item_type == "file_change") {
      changes = json_after_array(item, "changes")
      change_kind = json_get_string(changes, "kind")
      change_path = json_get_string(changes, "path")
      if (change_kind != "" && change_path != "") item_text = change_kind " " change_path
      else if (change_path != "") item_text = change_path
    }
    if (item_text == "") item_text = json_get_string(item, "command")
    if (item_text == "") item_text = json_get_string(item, "name")
    if (item_text == "") item_text = json_get_string(item, "tool")
    if (item_text == "") item_text = json_get_string(item, "query")
    if (item_text == "") item_text = json_get_string(item, "text")
    if (item_text == "") item_text = json_get_string(item, "message")
    if (item_text == "" && item_error != "") item_text = json_get_string(item_error, "message")
    if (item_text == "" && item_status != "") item_text = item_type " " item_status
    emit_text("tool", item_text)
  }
  if (!provider_failure && (type == "result" || type == "final" || subtype == "success" || subtype == "error")) emit_text("final", text)
  if (type == "turn.completed" && text != "") emit_text("final", text)

  status = json_top_string($0, "status")
  if (type == "result" && (json_top_string($0, "is_error", 1) == "true" || subtype ~ /^error/)) status = "failed"
  if (status == "" && type == "turn.completed") status = "success"
  if (status == "" && type == "turn.failed") status = "failed"
  if (status == "" && type == "error") status = "failed"
  if (status != "" && (type == "turn.completed" || type == "turn.failed" || type == "error" || type == "result" || type == "final")) {
    printf "status\t%s\n", status
    fflush()
  }

  usage_source = usage
  if (usage_source == "") usage_source = $0
  input = json_get_number(usage_source, "input_tokens")
  cached = json_get_number(usage_source, "cached_input_tokens")
  output = json_get_number(usage_source, "output_tokens")
  creation = json_get_number(usage_source, "cache_creation_input_tokens")
  read = json_get_number(usage_source, "cache_read_input_tokens")
  context = json_get_number(usage_source, "contextWindow")
  if (context == "") context = json_get_number(usage_source, "context_window")
  if ((type == "turn.completed" || type == "turn.failed" || type == "result" || type == "final") && (input != "" || cached != "" || output != "" || creation != "" || read != "" || context != "")) {
    printf "usage\t%s\t%s\t%s\t%s\t%s\t%s\n", input, cached, output, creation, read, context
    fflush()
  }
}

END {
  if (quota_pending) emit_text("quota", quota_reset == "" ? "unavailable" : quota_reset)
}
