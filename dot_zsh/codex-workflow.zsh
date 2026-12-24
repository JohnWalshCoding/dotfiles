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
    local -a agent=("${commands[codex-effort]}" coordinator -- "$prompt")
    # Same choice as topic in claude.zsh.
    if [[ -n "$REX_BLOCK" && -z "$TMUX" ]]; then
        rex window new "$name" --focus=false -c "$HOME/efforts" --env PATH -- "${agent[@]}" >/dev/null
    else
        tmux new-window -d -n "$name" -c "$HOME/efforts" "${agent[@]}"
    fi
}
