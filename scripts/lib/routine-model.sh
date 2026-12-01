ROUTINE_MODEL="${ROUTINE_MODEL:-claude-sonnet-5-5}"
ROUTINE_FLAGS=(--model "$ROUTINE_MODEL" --effort medium)

# The escalation rule a Sonnet routine run follows, with the exact command for its own bot.
routine_escalate() {
  printf '\n\nModel: this routine runs on Sonnet at medium effort. If it needs judgement you are not sure of, touches money, customers or production, or a fix fails twice, hand that part to Opus instead of pushing on: pipe a full brief (templates/brief.md) into `pingu-send %s --model claude-opus-5-5 --effort high --source %s --title "%s (Opus)"`, then stop (reply NO_REPLY unless something else in this run needs the owner). If this thread is already on Opus (its title ends in (Opus)), do it yourself: never hand over twice.\n' "$1" "$2" "$3"
}
