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
        else out = out "\\u" h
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

function emit_text(kind, value) {
  if (value != "") {
    gsub(/\r/, "", value)
    printf "%s\t%s\n", kind, value
    fflush()
  }
}

{
  if ($0 !~ /^[[:space:]]*\{/) {
    printf "malformed\tline %d\n", NR
    fflush()
    next
  }
  type = json_get_string($0, "type")
  subtype = json_get_string($0, "subtype")
  event = json_get_string($0, "event")

  text = json_get_string($0, "text")
  if (text == "") text = json_get_string($0, "message")
  if (text == "") text = json_get_string($0, "content")
  if (text == "") text = json_get_string($0, "result")
  if (text == "") text = json_get_string($0, "final_response")

  if (type == "assistant" || type == "assistant_message" || type == "agent_message" || type == "message") emit_text("narration", text)
  if (type == "tool_start" || type == "tool_use" || type == "exec.start" || event == "tool_start") emit_text("tool", text)
  if (type == "tool_result" || type == "tool_completion" || type == "exec.complete" || event == "tool_completion") emit_text("tool", text)
  if (type == "result" || type == "final" || type == "turn.completed" || subtype == "success" || subtype == "error") emit_text("final", text)

  status = json_get_string($0, "status")
  if (status != "") {
    printf "status\t%s\n", status
    fflush()
  }

  input = json_get_number($0, "input_tokens")
  cached = json_get_number($0, "cached_input_tokens")
  output = json_get_number($0, "output_tokens")
  creation = json_get_number($0, "cache_creation_input_tokens")
  read = json_get_number($0, "cache_read_input_tokens")
  context = json_get_number($0, "contextWindow")
  if (context == "") context = json_get_number($0, "context_window")
  if (input != "" || cached != "" || output != "" || creation != "" || read != "" || context != "") {
    printf "usage\t%s\t%s\t%s\t%s\t%s\t%s\n", input, cached, output, creation, read, context
    fflush()
  }
}
