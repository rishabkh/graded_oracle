"""PreToolUse hook on the shell and on the built-in GitHub tools (29 Dec
2026): in the cloud, a run pushes only to synthlab-sprint, commits only through
sprint.sh, and never opens or merges a pull request. Reads the tool call from stdin; exit 2 blocks it and
tells the agent why. hook.sh asks it only when SYNTH_LAB=1.

It reads the text of a command, so it stops mistakes and plain tries, not a
program written to get around it. That main takes no direct push is GitHub's
own rule, set on the repository. When in doubt it blocks: our scripts commit
and push by themselves and are not asked.
"""
import json
import re
import sys

BRANCH = "synthlab-sprint"
HARMLESS = {"-q", "--quiet", "-u", "--set-upstream", "-v", "--verbose", "-n",
            "--dry-run", "--porcelain", "--progress"}
OPTIONS = r"(?:\s+(?:-[CcR]\s+\S+|--?[\w-]+(?:=\S+)?))*"
PUSH = re.compile(r"\bgit\b" + OPTIONS + r"\s+push\b([^\n;|&)`]*)")
READS = re.compile(r"(^|_)(read|get|list|search)(_|$)")


def push_is_ours(rest):
    """Is this `git push <rest>` to synthlab-sprint and nothing else?"""
    words = re.sub(r"\d*>{1,2}\s*\S*", " ", rest).split()
    words = [w for w in words if w not in HARMLESS]
    if len(words) < 2 or words[0] != "origin":
        return False
    return all(re.fullmatch(rf"[\w./-]+:(refs/heads/)?{BRANCH}|{BRANCH}", w)
               for w in words[1:])


def why_not(tool, command):
    """None when the call may be made."""
    if tool.startswith("mcp__"):
        name = tool.rsplit("__", 1)[-1]
        return None if "github" not in tool.lower() or READS.search(name) \
            else f"{name} changes things at GitHub"
    text = re.sub(r"\\\n", " ", command)
    text = re.sub(r"[\"']", "", text)
    if any(not push_is_ours(m.group(1)) for m in PUSH.finditer(text)) or \
            re.search(r"\bgit\b" + OPTIONS + r"\s+(send-pack|http-push)\b",
                      text):
        return "this pushes to another place, or does not name its branch"
    if re.search(r"\bgit\b" + OPTIONS + r"\s+commit(-tree)?\b", text):
        return "this commits by hand"
    if re.search(r"\bgh\b" + OPTIONS + r"\s+pr\b", text):
        return "this is a pull request command"
    if re.search(r"\bgh\b" + OPTIONS + r"\s+api\b", text) and re.search(
            r"\s(-f|-F|--field|--raw-field|--input)\b|\bgraphql\b|"
            r"\s(-X|--method)[\s=]*(?!GET\b)\w", text):
        return "this changes things at GitHub"
    if "api.github.com" in text and re.search(
            r"\s(-X|--request|-d|--data[\w-]*|--json|-T|-F|--form)\b|"
            r"\b(post|put|patch|delete|graphql)\b", text, re.I):
        return "this changes things at GitHub"
    return None


if __name__ == "__main__":
    call = json.load(sys.stdin)
    why = why_not(call.get("tool_name") or "",
                  (call.get("tool_input") or {}).get("command") or "")
    if why:
        print(f"Not done: {why}. A run commits and pushes only with `bash "
              "synthlab/done/sprint.sh save WHAT YOU DID`, which goes to "
              f"{BRANCH}, and never opens or merges a pull request "
              "(synthlab/TASK.md).", file=sys.stderr)
        sys.exit(2)
