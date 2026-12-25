import assert from "node:assert/strict";
import test from "node:test";
import { visibleNotes, copyableActions } from "../assets/meeting-details.js";

test("notes hide only trailing recording stamps, keeping fenced text, literal comments and line endings", () => {
  const lines = ["Idea <!-- 0:05 -->", "- Note <!-- 1:02:10 -->", "After <!-- 1:23 --> the call",
    "~~~txt", "Code <!-- 0:12 -->", "~~~", "````", "```", "More <!-- 0:13 -->", "````",
    "End <!-- 43:55 -->", "Keep <!-- revised -->"];
  assert.equal(visibleNotes(lines.join("\r\n")), ["Idea", "- Note", ...lines.slice(2, 10), "End", lines[11]].join("\r\n"));
  assert.equal(visibleNotes(null), "");
  assert.equal(visibleNotes(""), "");
});

test("copy actions as readable text without inventing missing owners or deadlines", () => {
  assert.equal(copyableActions([
    { text: "Reserve the room", owner: "Studio", due: "Friday" },
    { text: "Review", due: "end of Q3" }, { text: "Check stock", owner: "You" }, { text: "Send proof" },
  ]), "- Reserve the room (Studio · Due Friday)\n- Review (Due end of Q3)\n- Check stock (You)\n- Send proof");
});
