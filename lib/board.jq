# The board's payloads (`orgami room board`): what each kind sends to the
# room's /api/board, and the cuts that bring one under the room's size limit.
# The shapes are the contract the room's page reads; lib/room.sh decides what
# is sent and when.

# A note's tags as written in its front matter — `[a, b]`, `a, b` or one bare
# word — to a list. The front matter is read as text (notes_parse), so a list
# arrives as the string it was written as.
def board_tags:
  tostring | ltrimstr("[") | rtrimstr("]") | split(",")
  | map(gsub("^\\s+|\\s+$"; "") | ltrimstr("\"") | rtrimstr("\"") | select(. != ""));

# notes_parse's object to the board's note. `file` stays home: it is a path on
# this machine, and nobody on the floor can open it.
def board_note:
  {id, author, date, repo, topic, tags: (.tags | board_tags),
   body: (.body | gsub("^\\n+"; "") | gsub("\\s+$"; ""))};

# Everything of a note the room would show, as one text for the screen: an id
# or a topic carries a key as easily as a body does.
def board_note_text:
  [.id, .topic, (.tags | join(" ")), .body] | join("\n");

# --- cuts, applied one at a time until the payload fits ---------------------

# A pull request's description, quoted under `quoted.body` in the now view, is
# the largest text a reading carries and the one the floor can do without: the
# pull request's own link stays.
def board_unquote:
  walk(if type == "object" and (.quoted | type) == "object" then .quoted |= del(.body) else . end);

# The oldest quarter of the notes. Newest first is the order the room shows.
def board_fewer_notes:
  .data.notes |= .[:((length * 3 / 4) | floor)];

def board_cut_mark: "\n\n_Cut to fit the room: the whole recap is longer._";

# The last quarter of the recap, said at the end of what is left.
def board_shorter_report:
  .data.markdown |= (rtrimstr(board_cut_mark) | .[:((length * 3 / 4) | floor)] + board_cut_mark);
