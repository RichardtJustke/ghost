#!/usr/bin/env bash
# Voice dictation backend. The shell records the microphone with pw-record and
# then calls:  dictation.sh process <audio.wav> <type|journal>
#
#   type     transcribe and type the text into the focused window
#   journal  transcribe, clean the text up with an LLM and append it to today's
#            journal file
#
# Transcription and cleanup use the Groq API. The key is read from
# $GROQ_API_KEY or ~/.config/ghost/groq_key.
# Optional environment:
#   GHOST_DICTATION_LANG   spoken language, or "auto" (default: the
#                          general.dictationLanguage setting, else pt)
#   GHOST_JOURNAL_DIR      journal folder (default: ~/Documentos/diario)
#   GHOST_DICTATION_MODEL  cleanup model (default: llama-3.3-70b-versatile)
#
# Prints the final text on stdout. On failure prints a short reason on stderr
# and exits non-zero.

set -o pipefail

KEY_FILE="${XDG_CONFIG_HOME:-$HOME/.config}/ghost/groq_key"
SETTINGS_FILE="${XDG_CONFIG_HOME:-$HOME/.config}/ghost/settings.json"
LANG_CODE="$GHOST_DICTATION_LANG"
if [ -z "$LANG_CODE" ] && [ -r "$SETTINGS_FILE" ]; then
    LANG_CODE=$(jq -r '.general.dictationLanguage // empty' "$SETTINGS_FILE" 2>/dev/null)
fi
LANG_CODE="${LANG_CODE:-pt}"
JOURNAL_DIR="${GHOST_JOURNAL_DIR:-$HOME/Documentos/diario}"
CLEANUP_MODEL="${GHOST_DICTATION_MODEL:-llama-3.3-70b-versatile}"
API="https://api.groq.com/openai/v1"

fail() { echo "$1" >&2; exit 1; }

api_key() {
    if [ -n "$GROQ_API_KEY" ]; then
        printf '%s' "$GROQ_API_KEY"
    elif [ -r "$KEY_FILE" ]; then
        tr -d '[:space:]' < "$KEY_FILE"
    fi
}

# Personal dictionary: one term per line in ~/.config/ghost/dictionary.txt.
# Sent to Whisper as a prompt so names and jargon are spelled correctly.
DICT_FILE="${XDG_CONFIG_HOME:-$HOME/.config}/ghost/dictionary.txt"
whisper_prompt() {
    local context="$1" terms=""
    if [ -r "$DICT_FILE" ]; then
        terms=$(grep -v '^[[:space:]]*\(#\|$\)' "$DICT_FILE" | head -n 60 | paste -sd, - | cut -c1-500)
    fi
    # Whisper only reads the last ~224 tokens, so keep the prompt short
    printf '%s %s' "${terms:+Termos: $terms.}" "$(printf '%s' "$context" | tail -c 300)"
}

transcribe() {
    local audio="$1" key="$2" context="$3" resp prompt
    local lang_args=()
    [ "$LANG_CODE" != auto ] && lang_args=(-F "language=$LANG_CODE")
    prompt=$(whisper_prompt "$context")
    local attempt err=""
    for attempt in 1 2 3; do
        resp=$(curl -sS --max-time 60 "$API/audio/transcriptions" \
            -H "Authorization: Bearer $key" \
            -F "file=@$audio" \
            -F "model=whisper-large-v3-turbo" \
            --form-string "prompt=$prompt" \
            "${lang_args[@]}" \
            -F "response_format=json") || { err="Sem conexão com a Groq"; sleep "$attempt"; continue; }
        err=$(jq -r '.error.message // empty' <<< "$resp" 2>/dev/null)
        [ -z "$err" ] && break
        err="Groq: $err"
        # a bad key will not get better by retrying
        case "$err" in *"Invalid API Key"*|*"invalid_api_key"*) break ;; esac
        sleep "$attempt"
    done
    [ -n "$err" ] && fail "$err"
    jq -r '.text // empty' <<< "$resp" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

cleanup() {
    local text="$1" key="$2" body resp out
    local prompt='Você recebe uma transcrição de voz em português de uma anotação pessoal de diário.
Reescreva-a com pontuação e parágrafos corretos, removendo vícios de fala ("é...", "tipo", "né", repetições, falsos começos).
Mantenha a primeira pessoa, o tom e TODO o conteúdo; não invente nada e não resuma.
Se houver uma lista de tarefas ou ideias, use tópicos com "- ".
Responda apenas com o texto final, sem comentários.'
    body=$(jq -n --arg m "$CLEANUP_MODEL" --arg s "$prompt" --arg u "$text" \
        '{model: $m, temperature: 0.2, messages: [{role: "system", content: $s}, {role: "user", content: $u}]}')
    resp=$(curl -sS --max-time 60 "$API/chat/completions" \
        -H "Authorization: Bearer $key" -H "Content-Type: application/json" \
        -d "$body") || { printf '%s' "$text"; return; }
    out=$(jq -r '.choices[0].message.content // empty' <<< "$resp" 2>/dev/null)
    # Keep the raw transcription if the cleanup step fails
    if [ -n "$out" ]; then printf '%s' "$out"; else printf '%s' "$text"; fi
}

# Paste through the clipboard on Hyprland. wtype sends its own keymap, which
# Firefox and Chromium-based apps ignore, so they get number-row keys instead
# of letters. The previous clipboard is restored afterwards.
paste_text_hyprland() {
    local text="$1" class mods mime
    [ -n "$HYPRLAND_INSTANCE_SIGNATURE" ] || return 1
    command -v wl-copy >/dev/null 2>&1 || return 1

    class=$(hyprctl activewindow -j 2>/dev/null | jq -r '.class // empty')
    case "${class,,}" in
        *kitty*|*foot*|*alacritty*|*wezterm*|*ghostty*|*konsole*|*terminal*|*xterm*|*st-256color*)
            mods="CTRL SHIFT" ;;
        *) mods="CTRL" ;;
    esac

    # Several chunks can be pasted in a row. The original clipboard is saved
    # only once, and only the last paste restores it, otherwise an earlier
    # restore would overwrite the text of a later chunk before it is pasted.
    local state="${XDG_RUNTIME_DIR:-/tmp}/ghost-dictation-clip" gen
    mkdir -p "$state"
    # a pending marker older than 10 s is stale (restorer was killed)
    if [ ! -e "$state/pending" ] || [ $(( $(date +%s) - $(stat -c %Y "$state/pending") )) -gt 10 ]; then
        rm -f "$state/saved" "$state/mime"
        mime=$(wl-paste --list-types 2>/dev/null | head -n1)
        if [ -n "$mime" ] && wl-paste --no-newline --type "$mime" > "$state/saved" 2>/dev/null; then
            printf '%s' "$mime" > "$state/mime"
        fi
    fi
    : > "$state/pending"
    gen="$$-$(date +%s%N)"
    printf '%s' "$gen" > "$state/gen"

    printf '%s' "$text" | wl-copy || return 1
    sleep 0.05
    hyprctl dispatch "hl.dsp.send_shortcut({ mods = \"$mods\", key = \"V\" })" >/dev/null 2>&1

    # Give the app time to read the clipboard before restoring it
    (
        sleep 0.8
        [ "$(cat "$state/gen" 2>/dev/null)" = "$gen" ] || exit 0
        if [ -s "$state/mime" ]; then
            wl-copy --type "$(cat "$state/mime")" < "$state/saved"
        fi
        rm -f "$state/saved" "$state/mime" "$state/pending"
    ) >/dev/null 2>&1 &
    return 0
}

type_text() {
    local text="$1"
    paste_text_hyprland "$text" && return 0
    if command -v wtype >/dev/null 2>&1; then
        wtype -- "$text" && return 0
    fi
    printf '%s' "$text" | wl-copy
    notify-send -a Ghost "Ditado copiado" "Instale o wtype para digitar direto. Por enquanto, cole com Ctrl+V." 2>/dev/null
}

append_journal() {
    local text="$1" file
    mkdir -p "$JOURNAL_DIR" || fail "Não foi possível criar $JOURNAL_DIR"
    file="$JOURNAL_DIR/$(date +%F).md"
    [ -s "$file" ] || printf '# %s\n' "$(date +%F)" > "$file"
    printf '\n## %s\n\n%s\n' "$(date +%H:%M)" "$text" >> "$file"
}

case "$1" in
    process)
        audio="$2"; mode="${3:-type}"
        [ -s "$audio" ] || fail "Nenhum áudio gravado"
        key=$(api_key)
        [ -n "$key" ] || fail "Chave da Groq não encontrada em $KEY_FILE"

        text=$(transcribe "$audio" "$key" "") || exit 1
        rm -f "$audio"
        [ -n "$text" ] || fail "Não entendi nada, tente de novo"

        if [ "$mode" = journal ]; then
            text=$(cleanup "$text" "$key")
            append_journal "$text"
        else
            type_text "$text"
        fi
        printf '%s\n' "$text"
        ;;
    # chunk <audio> [previous text]: transcribe one chunk, print the text.
    # The audio file is deleted on success and kept on failure.
    chunk)
        audio="$2"; context="$3"
        [ -s "$audio" ] || fail "Trecho de áudio vazio"
        key=$(api_key)
        [ -n "$key" ] || fail "Chave da Groq não encontrada em $KEY_FILE"
        text=$(transcribe "$audio" "$key" "$context") || exit 1
        rm -f "$audio"
        # On noise Whisper sometimes just repeats its prompt; drop that
        if [ "${#text}" -ge 6 ] && [[ "$context" == *"$text"* ]]; then text=""; fi
        printf '%s\n' "$text"
        ;;
    # type: type $GHOST_DICTATION_TEXT (or stdin) into the focused window
    type)
        text="${GHOST_DICTATION_TEXT-$(cat)}"
        [ -n "$text" ] && type_text "$text"
        ;;
    # journal: read the raw transcription from $GHOST_DICTATION_TEXT or stdin (one chunk per line),
    # clean it up in batches and append it to today's journal
    journal)
        key=$(api_key)
        batch=""; result=""
        flush_batch() {
            [ -n "$batch" ] || return
            local cleaned
            cleaned=$(cleanup "$batch" "$key")
            result="${result:+$result$'\n\n'}$cleaned"
            batch=""
        }
        while IFS= read -r line; do
            [ -n "$line" ] || continue
            batch="${batch:+$batch }$line"
            [ "${#batch}" -ge 4000 ] && flush_batch
        done < <(if [ -n "${GHOST_DICTATION_TEXT+x}" ]; then printf '%s\n' "$GHOST_DICTATION_TEXT"; else cat; fi)
        flush_batch
        [ -n "$result" ] || fail "Nada para salvar"
        append_journal "$result"
        ;;
    *)
        echo "uso: dictation.sh process <audio.wav> <type|journal>" >&2
        exit 2
        ;;
esac
