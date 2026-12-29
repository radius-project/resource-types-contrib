# ------------------------------------------------------------
# Copyright 2026 The Radius Authors.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
# ------------------------------------------------------------

# Print the literal `source` of each entry directly under `properties.recipes`
# of a `Radius.Core/recipePacks` resource in one Bicep file, one per line.
#
# Comments, `source` keys nested deeper in an entry (for example inside
# `parameters`), and values that aren't a single plain string (interpolations
# and expressions, including ternaries continued on the next line) are skipped.
# Conditional declarations (`= if (...) {`) are read. These fail with exit
# status 1: a source string with an escape sequence or a line break, an
# unterminated string or comment, unbalanced brackets, a resource loop of Recipe
# Packs, and a `properties`, `recipes` or recipe entry value that isn't an
# object literal, since its sources can't be read here.
#
# Usage: awk -f recipe-pack-sources.awk <pack>.bicep

{ text = text $0 "\n" }

function fail(message) {
    printf "Error: %s: %s\n", FILENAME, message > "/dev/stderr"
    failed = 1
    exit 1
}

# i points at the opening quote; returns the contents and leaves i after the
# closing quote. Interpolations are kept as `${}` so callers can skip them.
function read_string(   value, c) {
    if (substr(text, i, 3) == "'''") {
        c = index(substr(text, i + 3), "'''")
        if (!c) fail("unterminated multi-line string")
        value = substr(text, i + 3, c - 1)
        i += c + 5
        return value
    }
    i++
    value = ""
    while (1) {
        if (i > n) fail("unterminated string")
        c = substr(text, i, 1)
        if (c == "\n") fail("unterminated string")
        if (c == "\\") {
            value = value substr(text, i, 2)
            i += 2
            continue
        }
        if (c == "'") {
            i++
            return value
        }
        if (c == "$" && substr(text, i + 1, 1) == "{") {
            i += 2
            skip_interpolation()
            value = value "${}"
            continue
        }
        value = value c
        i++
    }
}

function skip_interpolation(   d, c) {
    d = 1
    while (d > 0) {
        if (i > n) fail("unterminated string interpolation")
        c = substr(text, i, 1)
        if (c == "'") {
            read_string()
            continue
        }
        if (c == "{") d++
        else if (c == "}") d--
        i++
    }
}

# A token that can start a member: the first token after `{`, `,` or a newline.
function token(kind, value) {
    if (member_start) {
        candidate = value
        candidate_kind = kind
    } else {
        candidate = ""
        candidate_kind = ""
    }
    member_start = 0
    pending = ""
    if (expect_value && object_required()) fail("the " key " value of a Recipe Pack must be an object literal")
    if (depth == 0) declaration(kind, value)
    if (kind == "string" && expect_value && key == "source" && depth == 4 && stack[1] == "pack" &&
        stack[2] == "properties" && stack[3] == "recipes" && index(value, "${") == 0) {
        if (index(value, "\\") || index(value, "\n")) fail("unsupported escape or line break in Recipe source")
        pending = value
    }
    expect_value = 0
}

# Track `resource <name> 'Radius.Core/recipePacks@<version>' =` at the top
# level; only the `{` that follows it opens a pack.
function declaration(kind, value) {
    if (decl == 0 && kind == "identifier" && value == "resource" && candidate == "resource") decl = 1
    else if (decl == 1 && kind == "identifier") decl = 2
    else if (decl == 2 && kind == "string" && value ~ /^Radius\.Core\/recipePacks@/) decl = 3
    else if (decl == 3 && kind == "other" && value == "=") decl = 4
    else if (decl == 4 && kind == "identifier" && value == "if") decl = 5
    else decl = 0
}

# True where the next value must be an object: a pack's `properties`, their
# `recipes`, and each recipe entry.
function object_required() {
    return (depth == 1 && stack[1] == "pack" && key == "properties") ||
        (depth == 2 && stack[1] == "pack" && stack[2] == "properties" && key == "recipes") ||
        (depth == 3 && stack[1] == "pack" && stack[2] == "properties" && stack[3] == "recipes")
}

# A source counts only when the string is the whole value. A newline ends the
# value unless the next line continues a ternary with `?` or `:`.
function flush_source() {
    if (pending != "") print pending
    pending = ""
    line_ended = 0
}

# Called before each significant character. On the same line, any further
# token cancels the pending source; after a line break, it ends the value.
function settle(c) {
    if (!line_ended) return
    if (c == "?" || c == ":") pending = ""
    flush_source()
}

function open_scope(label) {
    pending = ""
    depth++
    stack[depth] = label
    expect_value = 0
    member_start = 1
    candidate = ""
}

function close_scope(label, opener) {
    flush_source()
    opener = label == "]" ? "[" : label == ")" ? "(" : ""
    if (depth == 0 || (opener == "" && (stack[depth] == "[" || stack[depth] == "(")) ||
        (opener != "" && stack[depth] != opener)) fail("unbalanced brackets")
    depth--
    expect_value = 0
    member_start = 0
    candidate = ""
}

END {
    if (failed) exit 1
    n = length(text)
    i = 1
    depth = 0
    member_start = 1
    while (i <= n) {
        c = substr(text, i, 1)
        if (c == "/" && substr(text, i + 1, 1) == "/") {
            j = index(substr(text, i), "\n")
            i = j ? i + j - 1 : n + 1
            continue
        }
        if (c == "/" && substr(text, i + 1, 1) == "*") {
            j = index(substr(text, i + 2), "*/")
            if (!j) fail("unterminated comment")
            i += j + 3
            continue
        }
        if (c !~ /[ \t\r\n]/) settle(c)
        if (c == "'") {
            token("string", read_string())
            continue
        }
        if (c ~ /[A-Za-z_]/) {
            j = i
            while (j <= n && substr(text, j, 1) ~ /[A-Za-z0-9_]/) j++
            token("identifier", substr(text, i, j - i))
            i = j
            continue
        }
        if (c == "\n") {
            if (pending != "") line_ended = 1
            if (depth == 0) decl = 0
            member_start = 1
        } else if (c == ",") {
            flush_source()
            member_start = 1
        } else if (c == ":" && candidate != "") {
            key = candidate
            expect_value = 1
            candidate = ""
        } else if (c == "{") {
            if (depth == 0) {
                open_scope(decl == 4 || decl == 5 ? "pack" : "other")
                decl = 0
            } else {
                open_scope(expect_value ? key : "")
            }
        } else if (c == "[" || c == "(") {
            if (expect_value && object_required()) fail("the " key " value of a Recipe Pack must be an object literal")
            if (depth == 0 && decl == 4 && c == "[") fail("resource loops of Recipe Packs are not supported")
            open_scope(c)
        } else if (c == "}" || c == "]" || c == ")") {
            close_scope(c)
        } else if (c !~ /[ \t\r]/) {
            token("other", c)
        }
        i++
    }
    flush_source()
    if (depth != 0) fail("unbalanced brackets")
}
