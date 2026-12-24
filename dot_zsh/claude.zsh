function cm() {
    command claude --agent coordinator "$@"
}

function topic() {
    if [[ $# -eq 0 ]]; then
        echo "usage: topic <words describing the topic>"
        return 1
    fi
    local name="${(j:-:)@}"
    local -a agent=("${commands[claude]}" --agent coordinator
        "Topic: $*. Run /bearings with it if an effort matches; otherwise create a new topic effort around it. Then wait for my first question.")
    # tmux started inside Rex has REX_BLOCK too, so TMUX decides. Rex tabs don't
    # read ~/.zshrc, so hand over this shell's PATH.
    if [[ -n "$REX_BLOCK" && -z "$TMUX" ]]; then
        rex window new "$name" --focus=false -c "$HOME" --env PATH -- "${agent[@]}" >/dev/null
    else
        tmux new-window -d -n "$name" -c "$HOME" "${agent[@]}"
    fi
}

function claude() {
    if [[ $# -eq 0 && "$PWD" == "$HOME" ]]; then
        local reply
        read -k 1 "reply?Coordinator (c) or other work (o)? [o] "
        echo
        if [[ "$reply" == [cC] ]]; then
            command claude --agent coordinator
            return
        fi
    fi
    command claude "$@"
}
