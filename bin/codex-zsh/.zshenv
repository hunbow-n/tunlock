# Restore the user's startup directory before zsh reads its other startup files.
if [[ ${TUNLOCK_CODEX_ZDOTDIR-} == set:* ]]; then
    export ZDOTDIR=${TUNLOCK_CODEX_ZDOTDIR#set:}
else
    unset ZDOTDIR
fi
unset TUNLOCK_CODEX_ZDOTDIR

if [[ -r ${ZDOTDIR-$HOME}/.zshenv && ! ${ZDOTDIR-$HOME}/.zshenv -ef ${(%):-%N} ]]; then
    source "${ZDOTDIR-$HOME}/.zshenv"
fi
if [[ -n ${TUNLOCK_CODEX_LOCALE-} ]]; then
    export LANG="$TUNLOCK_CODEX_LOCALE" LC_ALL="$TUNLOCK_CODEX_LOCALE" LC_CTYPE="$TUNLOCK_CODEX_LOCALE"
    unset TUNLOCK_CODEX_LOCALE
fi
