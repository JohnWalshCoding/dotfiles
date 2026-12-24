function cx() {
    command codex-effort coordinator "$@"
}

function cxtopic() {
    if (( $# == 0 )); then
        print -u2 'usage: cxtopic <effort topic>'
        return 2
    fi
    local name="${(j:-:)@}"
    local prompt="Topic: $*. Use the bearings skill to reconcile the matching effort, report its current state, then wait for my first question. If nothing matches, ask for the intended goal before creating a record."
    tmux new-window -d -n "$name" -c "$HOME/efforts" \
        "${commands[codex-effort]}" coordinator -- "$prompt"
}
