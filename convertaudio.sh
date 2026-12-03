#!/usr/bin/env bash
# Version 1.4.4-single
#
# Audio track cleanup for a single MKV file.
#
# Usage: ./audiocleanupsingle.sh /path/to/file.mkv
#
# Keeps all English (eng/en) and undefined (und) audio tracks and
# removes everything else. Skipped entirely if the file has no
# English/und tracks (treated as foreign-only) or if nothing needs
# removing.
#
# Single-file mode:
#   - No lockfile, no directory walk, no process_file() wrapper.
#   - Exit 0 on success (updated, or nothing to do).
#   - Exit 1 on mkvmerge failure.
#   - Exit 2 on usage / missing file error.
#   - Exit 3 on missing dependency.
#
# 1.4.4 changes:
#   - The title-based language guess now comes from the shared track naming
#     block, which is identical in every script (see track-naming.sh).
#
# 1.4.3 changes:
#   - Audio tracks tagged und (undefined) are no longer kept blindly: if
#     the track title names another language (e.g. "Japanese Dolby Digital
#     5.1"), the track is treated as that language and removed with the
#     other non-English tracks. Und tracks with no language clue in the
#     title are still kept.
#
# 1.4.2 changes:
#   - mkvmerge exit code 1 (warnings only) is no longer treated as failure;
#     the output is valid, so it is kept instead of being deleted.
#   - Language detection is unchanged (uses .properties.language only).

# SET YOUR OPTIONS HERE -------------------------------------------------------------------------
MKVMERGE="/usr/bin/mkvmerge"
JQ="/usr/bin/jq"
# -----------------------------------------------------------------------------------------------

# --- Shared track naming rules (identical in every script) ---

# >>> TRACK NAMING BLOCK v1 >>>
# Shared track-naming rules. This block is IDENTICAL in every script that
# names tracks (convertsub.sh, mkv_metadata_normalize_single.sh,
# eac3convertsingle.sh, audiocleanupsingle.sh), so the scripts never rename
# each other's work. track-naming.sh is the source of truth: after editing
# it, copy the block into the scripts and run check-naming.sh.
#
# <Lang> is the language name, or UND_LABEL for an undefined (und) language.
#
#   Audio     <Lang> <Codec> <Channels>
#             <Lang> [<Role> ]Commentary <Codec> <Channels>
#             <Lang> <named commentary title as written> <Codec> <Channels>
#   Subtitle  <Lang>
#             <Lang> [<Role> ]Commentary[ - <Names>]
#             either of the above followed by " SDH" and/or " (Forced)"
#
# Callers pass the flags they read from the file (commentary, hearing
# impaired, forced). A track whose language is undefined but whose title
# names another language is "foreign" (TL_FOREIGN=1): callers leave its
# language tag and title alone.

UND_LABEL="${UND_LABEL:-English (und)}"

# 1 = distinguish DTS / DTS-HD MA / DTS-HD HRA / DTS:X and TrueHD Atmos
# 0 = plain "DTS" / "Dolby TrueHD"
AUDIO_PROFILE_DETAIL="${AUDIO_PROFILE_DETAIL:-1}"

# Trim leading/trailing whitespace without xargs (which breaks on quotes).
trim_whitespace() {
    local value="$1"

    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"

    printf '%s' "$value"
}

# Lowercase, replace every non-alphanumeric character with a space, and
# pad with spaces so whole-word matching is a simple substring test.
# "Director's Commentary" -> " director s commentary "
norm_words() {
    local s="${1,,}"
    s="${s//[^[:alnum:]]/ }"
    printf ' %s ' "$s"
}

# has_word "<title>" "<word>"  -> success if <word> is a whole word.
has_word() {
    local n
    n="$(norm_words "$1")"
    [[ "$n" == *" $2 "* ]]
}

language_name() {
    local lang="$1"

    # Use the base language from BCP 47-style tags such as en-US
    # or khk-Cyrl.
    lang="${lang%%[-_]*}"

    case "${lang,,}" in
        en|eng)            echo "English" ;;
        ja|jpn)            echo "Japanese" ;;
        fr|fra|fre)        echo "French" ;;
        de|ger|deu)        echo "German" ;;
        es|spa)            echo "Spanish" ;;
        it|ita)            echo "Italian" ;;
        pt|por)            echo "Portuguese" ;;
        ru|rus)            echo "Russian" ;;
        zh|zho|chi|cn|cmn) echo "Chinese" ;;
        yue)               echo "Cantonese" ;;
        ko|kor)            echo "Korean" ;;
        ar|ara)            echo "Arabic" ;;
        nl|dut|nld)        echo "Dutch" ;;
        sv|swe)            echo "Swedish" ;;
        no|nor|nb|nob|nn|nno) echo "Norwegian" ;;
        da|dan)            echo "Danish" ;;
        fi|fin)            echo "Finnish" ;;
        pl|pol)            echo "Polish" ;;
        cs|ces|cze)        echo "Czech" ;;
        sk|slk|slo)        echo "Slovak" ;;
        sl|slv)            echo "Slovenian" ;;
        hr|hrv)            echo "Croatian" ;;
        sr|srp)            echo "Serbian" ;;
        bg|bul)            echo "Bulgarian" ;;
        ro|ron|rum)        echo "Romanian" ;;
        hu|hun)            echo "Hungarian" ;;
        uk|ukr)            echo "Ukrainian" ;;
        tr|tur)            echo "Turkish" ;;
        el|gre|ell)        echo "Greek" ;;
        he|heb)            echo "Hebrew" ;;
        hi|hin)            echo "Hindi" ;;
        ta|tam)            echo "Tamil" ;;
        te|tel)            echo "Telugu" ;;
        th|tha)            echo "Thai" ;;
        vi|vie)            echo "Vietnamese" ;;
        id|ind)            echo "Indonesian" ;;
        ms|msa|may)        echo "Malay" ;;
        fil|tl|tgl)        echo "Filipino" ;;
        fa|fas|per)        echo "Persian" ;;
        ca|cat)            echo "Catalan" ;;
        *)                 echo "$1" ;;
    esac
}

channel_name() {
    case "$1" in
        1)       echo "Mono" ;;
        2)       echo "Stereo" ;;
        3)       echo "3.0" ;;
        4)       echo "4.0" ;;
        5)       echo "5.0" ;;
        6)       echo "5.1" ;;
        7)       echo "6.1" ;;
        8)       echo "7.1" ;;
        0|"")    echo "" ;;
        *)       echo "${1}ch" ;;
    esac
}

codec_name() {
    case "$1" in
        eac3)      echo "Dolby Digital Plus" ;;
        ac3)       echo "Dolby Digital" ;;
        truehd)    echo "Dolby TrueHD" ;;
        dts)       echo "DTS" ;;
        aac)       echo "AAC" ;;
        opus)      echo "Opus" ;;
        flac)      echo "FLAC" ;;
        pcm*)      echo "PCM" ;;
        vorbis)    echo "Vorbis" ;;
        *)         echo "${1^^}" ;;
    esac
}

# Audio codec display name, using the ffprobe profile where it adds
# information (Atmos, DTS-HD variants).
audio_codec_display() {
    local codec="$1"
    local profile="${2:-}"

    # E-AC-3 Atmos (always on).
    case "$codec|$profile" in
        "eac3|"*"Atmos"*) echo "Dolby Digital Plus Atmos"; return ;;
    esac

    if [[ "$AUDIO_PROFILE_DETAIL" -eq 1 ]]; then
        case "$codec|$profile" in
            "truehd|"*"Atmos"*)   echo "Dolby TrueHD Atmos"; return ;;
            "dts|"*"DTS:X"*)      echo "DTS:X"; return ;;
            "dts|"*"DTS-HD MA"*)  echo "DTS-HD MA"; return ;;
            "dts|"*"DTS-HD HRA"*) echo "DTS-HD HRA"; return ;;
        esac
    fi

    codec_name "$codec"
}

# Guess a language from words in a track title, for tracks whose language
# tag is undefined. Prints a language name, or nothing if none is found.
# "English" wins if it appears anywhere. Whole words only.
#   "Hong Kong Traditional" -> Chinese
#   "Latin American"        -> Spanish
infer_lang_from_title() {
    local n pair
    n="$(norm_words "$1")"

    if [[ "$n" == *" english "* ]]; then
        echo "English"
        return 0
    fi

    local map=(
        "chinese:Chinese" "mandarin:Chinese" "cantonese:Chinese"
        "traditional:Chinese" "simplified:Chinese" "hong kong:Chinese"
        "taiwan:Chinese" "taiwanese:Chinese"
        "japanese:Japanese" "korean:Korean" "french:French"
        "german:German" "spanish:Spanish" "castilian:Spanish"
        "latin american:Spanish" "portuguese:Portuguese"
        "brazilian:Portuguese" "italian:Italian" "russian:Russian"
        "arabic:Arabic" "dutch:Dutch" "flemish:Dutch" "swedish:Swedish"
        "norwegian:Norwegian" "danish:Danish" "finnish:Finnish"
        "polish:Polish" "czech:Czech" "slovak:Slovak"
        "slovenian:Slovenian" "croatian:Croatian" "serbian:Serbian"
        "bulgarian:Bulgarian" "romanian:Romanian" "hungarian:Hungarian"
        "ukrainian:Ukrainian" "turkish:Turkish" "greek:Greek"
        "hebrew:Hebrew" "hindi:Hindi" "tamil:Tamil" "telugu:Telugu"
        "thai:Thai" "vietnamese:Vietnamese" "indonesian:Indonesian"
        "malay:Malay" "filipino:Filipino" "tagalog:Filipino"
        "persian:Persian" "farsi:Persian" "catalan:Catalan"
    )

    for pair in "${map[@]}"; do
        if [[ "$n" == *" ${pair%%:*} "* ]]; then
            echo "${pair#*:}"
            return 0
        fi
    done

    return 0
}

# resolve_track_language "<language tag>" "<title>"
#
# Sets (globals, so it can be called without a subshell):
#   TL_DISPLAY   language label used in the title
#   TL_FOREIGN   1 if the tag is undefined but the title names another
#                language (callers leave such a track alone)
#   TL_INFERRED  the language named by the title, if any
#
# A defined tag gives its language name. An undefined tag (und or empty)
# gives UND_LABEL, so you can see the track was never tagged English; the
# tag itself is never rewritten.
resolve_track_language() {
    local lang="${1,,}"
    local title="$2"
    local base="${lang%%[-_]*}"

    TL_FOREIGN=0
    TL_INFERRED=""

    if [[ -z "$base" || "$base" == "und" ]]; then
        TL_INFERRED="$(infer_lang_from_title "$title")"

        if [[ -n "$TL_INFERRED" && "$TL_INFERRED" != "English" ]]; then
            TL_FOREIGN=1
            TL_DISPLAY="$TL_INFERRED"
        else
            TL_DISPLAY="$UND_LABEL"
        fi
    else
        TL_DISPLAY="$(language_name "$lang")"
    fi
}

# Determine whether a subtitle is SDH/CC/HI (whole words only, so
# "Chinese", "Hindi", "Hitchcock" and "Phil" are not misdetected).
is_sdh() {
    local title="$1"
    local hearing="$2"
    local n

    [[ "$hearing" == "1" ]] && return 0

    n="$(norm_words "$title")"

    [[ "$n" == *" sdh "*     ||
       "$n" == *" cc "*      ||
       "$n" == *" hi "*      ||
       "$n" == *" hearing "* ||
       "$n" == *" deaf "*    ||
       "$n" == *" caption "* ||
       "$n" == *" captions "* ]]
}

# Is this title a commentary track?
# True if it contains commentary-related words as whole words.
# "Director's Cut" (a "cut" word with no "commentary" word) is not.
is_commentary() {
    local title="$1"
    local w
    local found=1

    for w in commentary commentaries commentator commentators comments \
             director directors cast producer producers writer writers \
             screenwriter screenwriters filmmaker filmmakers composer \
             composers cinematographer cinematographers editor editors; do
        if has_word "$title" "$w"; then
            found=0
            break
        fi
    done

    [[ "$found" -ne 0 ]] && return 1

    if has_word "$title" cut &&
       ! has_word "$title" commentary &&
       ! has_word "$title" commentaries; then
        return 1
    fi

    return 0
}

# Prints "[Role[ & Role]...] Commentary", e.g. "Director & Cast Commentary"
# or just "Commentary" when no role word is present.
commentary_role_label() {
    local title="$1"
    local roles=()
    local role_str=""

    if has_word "$title" director || has_word "$title" directors; then
        roles+=("Director")
    fi
    if has_word "$title" cast; then
        roles+=("Cast")
    fi
    if has_word "$title" producer || has_word "$title" producers; then
        roles+=("Producer")
    fi
    if has_word "$title" writer || has_word "$title" writers ||
       has_word "$title" screenwriter || has_word "$title" screenwriters; then
        roles+=("Writer")
    fi
    if has_word "$title" filmmaker || has_word "$title" filmmakers; then
        roles+=("Filmmaker")
    fi
    if has_word "$title" composer || has_word "$title" composers; then
        roles+=("Composer")
    fi
    if has_word "$title" cinematographer || has_word "$title" cinematographers; then
        roles+=("Cinematographer")
    fi
    if has_word "$title" editor || has_word "$title" editors; then
        roles+=("Editor")
    fi

    if [[ ${#roles[@]} -gt 0 ]]; then
        role_str=$(printf '%s & ' "${roles[@]}")
        role_str="${role_str% & } "
    fi

    printf '%sCommentary' "$role_str"
}

# Prints whatever is left of a commentary title after removing the track's
# own language label, role, SDH and boilerplate words, i.e. the person's
# name(s).
#   "Commentary by Director Harold Remis"            -> "Harold Remis"
#   "Commentary with Harold Ramis and Judd Apatow"   -> "Harold Ramis and Judd Apatow"
#   "English Director Commentary"                    -> ""
#
# commentary_names "<title>" [audio 0/1] ["<language label>"]
#   audio=1 additionally ignores codec and channel words, so a title this
#   family of scripts generated earlier ("English Commentary Dolby Digital
#   Stereo") is not mistaken for a named commentary.
#   The language label ("English (und)", "Japanese", ...) is the track's own;
#   only its words are removed, so a name like "Mark French" survives on an
#   English track.
commentary_names() {
    local title="$1"
    local audio="${2:-0}"
    local lang_disp="${3:-}"
    local t w lw core own
    local words=()
    local out=()
    # Kept in a variable: a literal "}" inside the bracket expression
    # would otherwise terminate the ${...//.../...} expansion early.
    local seps='[][(){}:,;]'

    # Words of the track's own language label, e.g. "English (und)" ->
    # english, und (plus "eng").
    own="$(norm_words "$lang_disp") und "
    [[ "$own" == *" english "* ]] && own+="eng "

    # Brackets and similar become spaces; hyphens inside names survive.
    t="${title//$seps/ }"
    read -ra words <<< "$t"

    for w in ${words[@]+"${words[@]}"}; do
        # Keep "&" as a connector between names.
        if [[ "$w" == "&" ]]; then
            out+=("&")
            continue
        fi

        lw="${w,,}"
        lw="${lw%\'s}"
        lw="${lw%’s}"
        core="${lw//[^[:alnum:]]/}"

        # Punctuation-only tokens such as "-" are dropped.
        [[ -z "$core" ]] && continue

        # The track's own language label.
        [[ "$own" == *" $core "* ]] && continue

        case "$core" in
            audio|track|cut|commentary|commentaries|commentator|\
            commentators|comments|by|with|featuring|feat|the|\
            forced|default|subtitle|subtitles|sub|subs|pgs|\
            director|directors|cast|producer|producers|writer|writers|\
            screenwriter|screenwriters|filmmaker|filmmakers|composer|\
            composers|cinematographer|cinematographers|editor|editors|\
            sdh|cc|hi|hearing|impaired|deaf|closed|caption|captions)
                continue ;;
        esac

        if [[ "$audio" == "1" ]]; then
            case "$core" in
                dolby|digital|plus|atmos|truehd|dts|hd|ma|hra|x|aac|opus|\
                flac|pcm|vorbis|ac3|eac3|stereo|mono|surround|lossless|\
                mp2|mp3|[0-9]*)
                    continue ;;
            esac
        fi

        out+=("$w")
    done

    # Drop dangling connectors at either end.
    while [[ ${#out[@]} -gt 0 &&
             ( "${out[0],,}" == "and" || "${out[0]}" == "&" ) ]]; do
        out=("${out[@]:1}")
    done
    while [[ ${#out[@]} -gt 0 ]]; do
        w="${out[${#out[@]}-1]}"
        if [[ "${w,,}" == "and" || "$w" == "&" ]]; then
            out=("${out[@]:0:${#out[@]}-1}")
        else
            break
        fi
    done

    printf '%s' "${out[*]:-}"
}

# build_audio_title "<current title>" "<language label>" "<codec label>" \
#                   "<channel label>" [commentary flag 0/1]
#
# The current title is reduced to its "core" by stripping a leading
# language label and trailing codec/channel text (from this family of
# scripts or another tool), so running any script twice, or running the
# scripts in any order, gives the same title.
#
#   * Commentary that carries a name is kept as written:
#       "Commentary by Director Harold Remis"
#           -> "<Lang> Commentary by Director Harold Remis <Codec> <Ch>"
#       "Director Commentary - Harold Remis"
#           -> "<Lang> Director Commentary - Harold Remis <Codec> <Ch>"
#   * Unnamed commentary becomes "<Lang> [Role] Commentary <Codec> <Ch>".
#   * A track flagged as commentary whose title does not say so becomes
#     "<Lang> Commentary[ - <Names>] <Codec> <Ch>".
#   * Everything else becomes "<Lang> <Codec> <Ch>".
build_audio_title() {
    local title="$1" lang_disp="$2" codec_disp="$3" ch_disp="$4"
    local comment_flag="${5:-0}"
    local core pfx alt suffix_re codec_re ch_re names result

    codec_re='(Dolby[[:space:]]+(Digital([[:space:]]+Plus)?|TrueHD)([[:space:]]+Atmos)?|DTS(-HD[[:space:]]+(MA|HRA)|:X)?|AAC|Opus|FLAC|PCM|Vorbis|MP[23])'
    ch_re='(Mono|Stereo|[0-9]+\.[0-9]|[0-9]+ch)'
    suffix_re="^(.*[^[:space:]])[[:space:]]+(${codec_re}([[:space:]]+${ch_re})?|${ch_re})\$"

    core="$(trim_whitespace "$title")"

    shopt -s nocasematch

    pfx="${lang_disp} "
    if [[ "${core,,}" == "${pfx,,}"* ]]; then
        core="$(trim_whitespace "${core:${#pfx}}")"
    elif [[ "$lang_disp" == *" ("* ]]; then
        # e.g. "English (und)": also accept a plain "English " prefix.
        alt="${lang_disp%% (*} "
        if [[ "${core,,}" == "${alt,,}"* ]]; then
            core="$(trim_whitespace "${core:${#alt}}")"
        fi
    fi

    # Strip codec/channel suffixes repeatedly: the pattern is greedy, so
    # "... DTS-HD MA 5.1" loses "5.1" first and "DTS-HD MA" on the next
    # pass. The current codec label is also stripped literally, which
    # covers codec names the pattern does not know.
    while :; do
        if [[ "$core" =~ $suffix_re ]]; then
            core="$(trim_whitespace "${BASH_REMATCH[1]}")"
        elif [[ -n "$codec_disp" && "${core,,}" == *" ${codec_disp,,}" ]]; then
            core="$(trim_whitespace "${core:0:$(( ${#core} - ${#codec_disp} - 1 ))}")"
        else
            break
        fi
    done

    shopt -u nocasematch

    if is_commentary "$core"; then
        names="$(commentary_names "$core" 1 "$lang_disp")"

        if [[ -n "$names" ]]; then
            result="$lang_disp $core $codec_disp $ch_disp"
        else
            result="$lang_disp $(commentary_role_label "$core") $codec_disp $ch_disp"
        fi
    elif [[ "$comment_flag" == "1" ]]; then
        # Flagged as commentary in the file, but the title does not say so.
        names="$(commentary_names "$core" 1 "$lang_disp")"

        if [[ -n "$names" ]]; then
            result="$lang_disp Commentary - $names $codec_disp $ch_disp"
        else
            result="$lang_disp Commentary $codec_disp $ch_disp"
        fi
    else
        result="$lang_disp $codec_disp $ch_disp"
    fi

    trim_whitespace "$result"
}

# build_subtitle_title "<current title>" "<language label>" \
#                      "<hearing impaired flag 0/1>" "<forced flag 0/1>" \
#                      [commentary flag 0/1]
#
#   English
#   English Commentary
#   English Director & Cast Commentary - Harold Remis
#   English SDH
#   English Commentary SDH
#   English (Forced)
build_subtitle_title() {
    local title="$1" lang_disp="$2" hearing="$3" forced="$4"
    local comment_flag="${5:-0}"
    local result names

    if is_commentary "$title" || [[ "$comment_flag" == "1" ]]; then
        result="$lang_disp $(commentary_role_label "$title")"

        names="$(commentary_names "$title" 0 "$lang_disp")"
        if [[ -n "$names" ]]; then
            result+=" - $names"
        fi
    else
        result="$lang_disp"
    fi

    # Preserve SDH/CC/HI designation.
    if is_sdh "$title" "$hearing"; then
        result+=" SDH"
    fi

    if [[ "$forced" == "1" ]]; then
        result+=" (Forced)"
    fi

    trim_whitespace "$result"
}
# <<< TRACK NAMING BLOCK v1 <<<

# 🔍 Check for required tools
if [ ! -x "$JQ" ]; then
    echo "❌ jq not found at $JQ"
    exit 3
fi
if [ ! -x "$MKVMERGE" ]; then
    echo "❌ mkvmerge not found at $MKVMERGE"
    exit 3
fi

# 📁 Check file argument
if [ -z "$1" ]; then
    echo "Usage: $0 <file.mkv>"
    exit 2
fi

INPUT_FILE="$1"

if [ ! -f "$INPUT_FILE" ]; then
    echo "❌ File not found: $INPUT_FILE"
    exit 2
fi

# 📦 Process the file
echo -e "\n📦 Processing: $INPUT_FILE"

json=$("$MKVMERGE" -J "$INPUT_FILE") || {
    echo "❌ mkvmerge -J failed on: $INPUT_FILE"
    exit 1
}

# 🎯 All audio tracks: id:lang
all_audio_info=$(echo "$json" | "$JQ" -r \
    '.tracks[] | select(.type=="audio") |
     "\(.id):\(.properties.language // "und")"')

# 🎯 Tracks to keep: ALL eng/en/und (as you wanted)
mapfile -t wanted_tracks < <(echo "$json" | "$JQ" -r \
    '.tracks[] | select(.type=="audio" and
      (.properties.language=="eng" or .properties.language=="en" or .properties.language=="und")) | .id')

# 🌐 Undefined-language tracks: let the title decide if it names a language.
# A track tagged und but titled e.g. "Japanese 5.1" is not English.
declare -A foreign_und=()
mapfile -t und_lines < <(echo "$json" | "$JQ" -r '
    .tracks[] | select(.type=="audio" and .properties.language=="und") |
    "\(.id)\t\((.properties.track_name // "") | gsub("[\r\n\t]+"; " "))"')

if [ ${#und_lines[@]} -gt 0 ]; then
    filtered=()
    for id in "${wanted_tracks[@]}"; do
        inferred=""
        for line in "${und_lines[@]}"; do
            if [[ "${line%%$'\t'*}" == "$id" ]]; then
                inferred="$(infer_lang_from_title "${line#*$'\t'}")"
                break
            fi
        done

        if [[ -n "$inferred" && "$inferred" != "English" ]]; then
            foreign_und["$id"]="$inferred"
        else
            filtered+=("$id")
        fi
    done
    wanted_tracks=("${filtered[@]}")
fi

if [ ${#wanted_tracks[@]} -eq 0 ]; then
    echo "⏭️ Skipping (foreign-only): No matching English/und audio tracks."
    exit 0
fi

# ✅ Compute tracks to remove using associative array
declare -A keep_set_map=()
for id in "${wanted_tracks[@]}"; do keep_set_map["$id"]=1; done

remove_info=()
while IFS= read -r entry; do
    id="${entry%%:*}"
    lang="${entry#*:}"
    if [[ -z ${keep_set_map[$id]} ]]; then
        if [[ -n ${foreign_und[$id]} ]]; then
            remove_info+=("$id:$lang(title says ${foreign_und[$id]})")
        else
            remove_info+=("$id:$lang")
        fi
    fi
done <<< "$all_audio_info"

# ✅ Log
echo "🔊 Keeping audio track IDs: ${wanted_tracks[*]}"
if [ ${#remove_info[@]} -gt 0 ]; then
    echo "🗑️ Removing audio tracks: ${remove_info[*]}"
else
    echo "👌 No audio tracks to remove. Skipping rewrite."
    exit 0
fi

# 📦 Build mkvmerge args (single --audio-tracks with comma list)
output_file="${INPUT_FILE%.mkv}.tmp.mkv"
audio_ids=$(IFS=,; echo "${wanted_tracks[*]}")

"$MKVMERGE" -o "$output_file" --audio-tracks "$audio_ids" "$INPUT_FILE"
rc=$?

# mkvmerge: 0 = success, 1 = finished with warnings (output is valid),
# 2 = error (output is not usable).
if [ "$rc" -ge 2 ]; then
    echo "❌ Error processing file! (mkvmerge exit code $rc)"
    rm -f "$output_file"
    exit 1
fi

if [ "$rc" -eq 1 ]; then
    echo "⚠️ mkvmerge finished with warnings; keeping the output."
fi

if [ -f "$output_file" ]; then
    mv -f "$output_file" "$INPUT_FILE"
    echo "✅ Updated: $INPUT_FILE"
    exit 0
else
    echo "❌ Error: Temporary file was not created."
    exit 1
fi
