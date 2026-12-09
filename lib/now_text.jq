# The text of `orgami now`, from the view now_view builds:
#   jq -r -L lib -f lib/now_text.jq <view.json>
# The rendering itself lives in now.jq (now_render_text), so `now --json` can
# carry the same text in its `text` field from one program.
include "now";

now_render_text
