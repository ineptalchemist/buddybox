# sandbox-home/.bashrc — the shell inside the ricebuddy sandbox.
#
# sandbox-home is $HOME inside the sandbox and a real directory on the host, so
# anything written here survives across launches.

case $- in
  *i*) ;;
  *) return ;;
esac

PS1='[sandbox] \w \$ '

alias ll='ls -alF'
alias la='ls -A'

# nix is available (bound at /usr/bin/nix and on PATH) and talks to the host
# daemon. `opencode` is on PATH and reads this home.
printf '\n  ricebuddy — you are inside a bubblewrap sandbox.\n'
printf '  No sudo. The repo is your working directory. Run `opencode` to start.\n\n'
