#!/usr/bin/env python3
"""
build_docs.py - Single-source-of-truth documentation builder for conv_accel (CMPG307).

Reads canonical Markdown files from:
  - docs/design.md
  - docs/architecture/*.md
  - docs/journey/*.md

And generates:
  1. Standalone, Overleaf/pdflatex-ready LaTeX (.tex) files in:
       - docs/architecture/tex/*.tex
       - docs/journey/tex/*.tex
       - docs/journey/tex/journey_master.tex (all 5 stages in one book)
  2. Offline-friendly JS bundle for the interactive Learning Hub:
       - docs/journey/assets/journey_data.js
  3. Runs a built-in LaTeX syntax validator (balanced braces/envs, no raw UTF-8 box chars).
"""
import json
import os
import re
import sys

REPO = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
DOCS = os.path.join(REPO, "docs")

# Clean ASCII replacements inside verbatim code blocks (so standard pdflatex never chokes)
VERBATIM_MAP = {
    "─": "-", "│": "|", "┌": "+", "┐": "+", "└": "+", "┘": "+",
    "┬": "+", "┴": "+", "├": "+", "┤": "+", "┼": "+", "⋮": ":",
    "▶": ">", "◀": "<", "▼": "v", "▲": "^",
    "→": "->", "←": "<-", "↔": "<->", "⇒": "=>",
    "×": "x", "−": "-", "–": "--", "—": "---",
    "≤": "<=", "≥": ">=", "≠": "!=", "≈": "~=",
    "µ": "u", "²": "^2", "·": "*", "…": "...",
    "⌈": "ceil(", "⌉": ")", "⌊": "floor(", "⌋": ")",
    "§": "Sec. ",
    "‘": "'", "’": "'", "“": '"', "”": '"',
}

# Prose Unicode -> clean pdflatex math/text commands
PROSE_UNICODE_MAP = {
    "→": r"$\rightarrow$",
    "←": r"$\leftarrow$",
    "↔": r"$\leftrightarrow$",
    "⇒": r"$\Rightarrow$",
    "×": r"$\times$",
    "−": r"$-$",
    "–": "--",
    "—": "---",
    "≤": r"$\le$",
    "≥": r"$\ge$",
    "≠": r"$\ne$",
    "≈": r"$\approx$",
    "µ": r"$\mu$",
    "²": r"$^2$",
    "·": r"$\cdot$",
    "…": r"\ldots{}",
    "§": r"\S{}",
    "⌈": r"$\lceil$",
    "⌉": r"$\rceil$",
    "⌊": r"$\lfloor$",
    "⌋": r"$\rfloor$",
    "‘": "`", "’": "'", "“": "``", "”": "''",
    "\u00a0": "~",
}


def sanitize_verbatim(text):
    for k, v in VERBATIM_MAP.items():
        text = text.replace(k, v)
    # Strip any remaining non-ASCII inside verbatim
    return "".join(ch if ord(ch) < 128 else "?" for ch in text)


def escape_tex_plain(text):
    """Escape plain LaTeX text (outside math and inline code)."""
    out = []
    for ch in text:
        if ch in PROSE_UNICODE_MAP:
            out.append(PROSE_UNICODE_MAP[ch])
        elif ch == "\\":
            out.append(r"\textbackslash{}")
        elif ch == "{":
            out.append(r"\{")
        elif ch == "}":
            out.append(r"\}")
        elif ch == "$":
            out.append(r"\$")
        elif ch == "&":
            out.append(r"\&")
        elif ch == "%":
            out.append(r"\%")
        elif ch == "#":
            out.append(r"\#")
        elif ch == "_":
            out.append(r"\_")
        elif ch == "^":
            out.append(r"\textasciicircum{}")
        elif ch == "~":
            out.append(r"\textasciitilde{}")
        elif ord(ch) < 128:
            out.append(ch)
        else:
            out.append(" ")
    return "".join(out)


def escape_inline_code(code):
    """Render inline `code` safely via \\texttt{...}."""
    code = sanitize_verbatim(code)
    esc = []
    for ch in code:
        if ch == "\\":
            esc.append(r"\textbackslash{}")
        elif ch in "{}$&#_%":
            esc.append("\\" + ch)
        elif ch == "^":
            esc.append(r"\textasciicircum{}")
        elif ch == "~":
            esc.append(r"\textasciitilde{}")
        elif ch == "`":
            esc.append(r"\textasciigrave{}")
        else:
            esc.append(ch)
    return r"\texttt{" + "".join(esc) + "}"


def split_md_table_row(line):
    """Split a Markdown table row on '|' while respecting inline code spans and escaped '\\|'."""
    s = line.strip()
    if s.startswith("|"):
        s = s[1:]
    if s.endswith("|") and not s.endswith(r"\|"):
        s = s[:-1]
    cells = []
    cur = []
    in_code = False
    i = 0
    while i < len(s):
        ch = s[i]
        if ch == "\\" and not in_code and i + 1 < len(s) and s[i + 1] == "|":
            cur.append("|")
            i += 2
            continue
        if ch == "`":
            in_code = not in_code
            cur.append(ch)
            i += 1
            continue
        if ch == "|" and not in_code:
            cells.append("".join(cur).strip())
            cur = []
            i += 1
            continue
        cur.append(ch)
        i += 1
    cells.append("".join(cur).strip())
    return cells


def convert_inline(line):
    """Convert inline markdown (math, inline code, links, bold, italic) to LaTeX."""
    line = line.replace("&nbsp;", " ")
    # Protect inline math ($...$) and inline code (`...`) first via token placeholders
    tokens = []

    def stash(val):
        idx = len(tokens)
        tokens.append(val)
        return f"\x00TOK{idx}\x00"

    # 1. Double-backtick inline code `` ... `` (e.g. `` `ifdef OVERLAPPED ``), then single `...`
    line = re.sub(r"``\s*([^`]*`[^`]*|.+?)\s*``", lambda m: stash(escape_inline_code(m.group(1).strip())), line)
    line = re.sub(r"`([^`]+)`", lambda m: stash(escape_inline_code(m.group(1))), line)

    # 2. Inline math $...$ (single dollar, not $$)
    def stash_math(m):
        inner = m.group(1)
        # Keep LaTeX math untouched, just normalize unicode minus/times if any
        inner = inner.replace("−", "-").replace("×", r"\times ").replace("≤", r"\le ").replace("≥", r"\ge ")
        return stash(f"${inner}$")

    line = re.sub(r"(?<!\$)\$(?!\$)([^$\n]+?)(?<!\$)\$(?!\$)", stash_math, line)

    # 3. Markdown links [label](url) -> keep label
    line = re.sub(r"\[([^\]]+)\]\(([^)]+)\)", lambda m: m.group(1), line)

    # 4. Bold **...** and Italic *...*
    line = re.sub(r"\*\*([^*]+)\*\*", lambda m: stash(r"\textbf{" + escape_tex_plain(m.group(1)) + "}"), line)
    line = re.sub(r"(?<!\*)\*([^*]+)\*(?!\*)", lambda m: stash(r"\textit{" + escape_tex_plain(m.group(1)) + "}"), line)

    # 5. Escape remaining plain text (skipping placeholders)
    parts = re.split(r"(\x00TOK\d+\x00)", line)
    rendered = []
    for p in parts:
        m = re.match(r"^\x00TOK(\d+)\x00$", p)
        if m:
            rendered.append(tokens[int(m.group(1))])
        else:
            rendered.append(escape_tex_plain(p))
    result = "".join(rendered)
    # Resolve nested tokens (e.g., bold containing inline code)
    for _ in range(3):
        if "\x00TOK" not in result:
            break
        result = re.sub(r"\x00TOK(\d+)\x00", lambda m: tokens[int(m.group(1))], result)
    return result


def md_to_tex_body(md_text, demote_headings=0):
    """Convert Markdown text into a clean LaTeX body (without document preamble)."""
    lines = md_text.splitlines()
    out = []
    i = 0
    list_stack = []  # stack of (indent, "itemize" | "enumerate")

    def close_lists_to(min_indent=-1):
        while list_stack and list_stack[-1][0] >= min_indent:
            _, kind = list_stack.pop()
            out.append(rf"\end{{{kind}}}")

    title = None

    while i < len(lines):
        raw = lines[i]
        indent = len(raw) - len(raw.lstrip(" "))
        s = raw.strip()

        # Blank line
        if not s:
            close_lists_to(0)
            out.append("")
            i += 1
            continue

        # Horizontal rule
        if re.match(r"^-{3,}$", s):
            close_lists_to(0)
            out.append(r"\medskip\hrule\medskip")
            i += 1
            continue

        # Fenced code block
        if s.startswith("```"):
            close_lists_to(0)
            code_lines = []
            i += 1
            while i < len(lines) and not lines[i].strip().startswith("```"):
                code_lines.append(sanitize_verbatim(lines[i]))
                i += 1
            i += 1  # skip closing ```
            max_len = max((len(cl) for cl in code_lines), default=0)
            vsize = r"\scriptsize" if max_len > 92 else r"\footnotesize"
            out.append("{" + vsize)
            out.append(r"\begin{verbatim}")
            out.extend(code_lines)
            out.append(r"\end{verbatim}")
            out.append("}")
            continue

        # Display math $$ ... $$
        if s.startswith("$$"):
            close_lists_to(0)
            if s.endswith("$$") and len(s) > 4:
                math_body = s[2:-2].strip()
                out.append(r"\[")
                out.append(math_body)
                out.append(r"\]")
                i += 1
            else:
                math_lines = [s[2:]]
                i += 1
                while i < len(lines) and not lines[i].strip().endswith("$$"):
                    math_lines.append(lines[i])
                    i += 1
                if i < len(lines):
                    math_lines.append(lines[i].strip()[:-2])
                    i += 1
                out.append(r"\[")
                out.extend(math_lines)
                out.append(r"\]")
            continue

        # Headings (strip manual leading "1. " / "2.1 " numbering so LaTeX doesn't double-number)
        hm = re.match(r"^(#{1,4})\s+(.*)$", s)
        if hm:
            close_lists_to(0)
            lvl = len(hm.group(1))
            htxt = hm.group(2).strip()
            if lvl == 1 and title is None:
                title = htxt
                if demote_headings == 0:
                    i += 1
                    continue
            htxt_clean = re.sub(r"^\d+(?:\.\d+)*\.?\s+", "", htxt)
            eff = lvl + demote_headings
            cmd = {1: "section", 2: "section", 3: "subsection", 4: "subsubsection"}.get(eff, "paragraph")
            if demote_headings > 0 and lvl == 1:
                cmd = "section"
            elif demote_headings > 0 and lvl == 2:
                cmd = "subsection"
            elif demote_headings > 0 and lvl >= 3:
                cmd = "subsubsection"
            out.append(f"\\{cmd}{{{convert_inline(htxt_clean)}}}")
            i += 1
            continue

        # Blockquote
        if s.startswith(">"):
            close_lists_to(0)
            q_lines = []
            while i < len(lines) and lines[i].strip().startswith(">"):
                q_lines.append(lines[i].strip().lstrip(">").strip())
                i += 1
            out.append(r"\begin{quote}")
            out.append(convert_inline(" ".join(q_lines)))
            out.append(r"\end{quote}")
            continue

        # Markdown Table
        if s.startswith("|") and i + 1 < len(lines) and re.match(r"^\|[\s:|-]+\|?$", lines[i + 1].strip()):
            close_lists_to(0)
            tbl_lines = []
            while i < len(lines) and lines[i].strip().startswith("|"):
                tbl_lines.append(lines[i].strip())
                i += 1
            header = split_md_table_row(tbl_lines[0])
            aligns = split_md_table_row(tbl_lines[1])
            ncols = len(header)
            parsed_rows = []
            for row_line in tbl_lines[2:]:
                cells = split_md_table_row(row_line)
                while len(cells) < ncols:
                    cells.append("")
                parsed_rows.append(cells[:ncols])

            # Choose compact l/c/r for short columns and ragged-right L (X) for wider text columns
            col_max = [len(re.sub(r"[`*_$\\]", "", header[j])) for j in range(ncols)]
            for r in parsed_rows:
                for j in range(ncols):
                    plain = re.sub(r"[`*_$\\]", "", r[j])
                    if len(plain) > col_max[j]:
                        col_max[j] = len(plain)
            col_specs = []
            for j in range(ncols):
                al = aligns[j] if j < len(aligns) else ""
                if col_max[j] <= 18 and ncols >= 4:
                    if al.startswith(":") and al.endswith(":"):
                        col_specs.append("c")
                    elif al.endswith(":"):
                        col_specs.append("r")
                    else:
                        col_specs.append("l")
                else:
                    col_specs.append("L")
            if "L" not in col_specs:
                widest = max(range(ncols), key=lambda j: col_max[j])
                col_specs[widest] = "L"
            col_spec = "".join(col_specs)
            out.append(r"\begin{center}")
            out.append(r"\small\sloppy")
            out.append(rf"\begin{{tabularx}}{{\textwidth}}{{{col_spec}}}")
            out.append(r"\toprule")
            out.append(" & ".join(r"\textbf{" + convert_inline(h).replace(r"\_", r"\_\allowbreak ") + "}" for h in header) + r" \\")
            out.append(r"\midrule")
            for cells in parsed_rows:
                out.append(" & ".join(convert_inline(c).replace(r"\_", r"\_\allowbreak ") for c in cells) + r" \\")
            out.append(r"\bottomrule")
            out.append(r"\end{tabularx}")
            out.append(r"\end{center}")
            continue

        # Unordered or Ordered list (supports proper nested sub-lists!)
        ul = re.match(r"^[-*]\s+(.*)$", s)
        ol = re.match(r"^\d+\.\s+(.*)$", s)
        if ul or ol:
            kind = "itemize" if ul else "enumerate"
            item_txt = ul.group(1) if ul else ol.group(1)
            # Close deeper lists
            while list_stack and list_stack[-1][0] > indent:
                _, k = list_stack.pop()
                out.append(rf"\end{{{k}}}")
            # If same indent but different list type, switch
            if list_stack and list_stack[-1][0] == indent and list_stack[-1][1] != kind:
                _, k = list_stack.pop()
                out.append(rf"\end{{{k}}}")
            # Open new list if needed
            if not list_stack or list_stack[-1][0] < indent:
                list_stack.append((indent, kind))
                out.append(rf"\begin{{{kind}}}")
            pad = "  " * len(list_stack)
            out.append(f"{pad}\\item {convert_inline(item_txt)}")
            i += 1
            continue

        # Normal paragraph line (preserve Markdown two-space hard line breaks as \\)
        close_lists_to(0)
        hard_br = raw.endswith("  ")
        out.append(convert_inline(s) + (r" \\" if hard_br else ""))
        i += 1

    close_lists_to(0)
    return title or "Convolution Accelerator", "\n".join(out)


def wrap_standalone_tex(title, body, subtitle="CMPG307 --- VLSI Design (Fall 2026)"):
    clean_title = convert_inline(title)
    return (
        r"\documentclass[10pt,a4paper]{article}" "\n"
        r"\usepackage[margin=1.85cm,headheight=14pt]{geometry}" "\n"
        r"\usepackage[T1]{fontenc}" "\n"
        r"\usepackage[utf8]{inputenc}" "\n"
        r"\usepackage{lmodern}" "\n"
        r"\usepackage{amsmath,amssymb}" "\n"
        r"\usepackage{booktabs,tabularx,array,colortbl}" "\n"
        r"\newcolumntype{L}{>{\raggedright\arraybackslash}X}" "\n"
        r"\usepackage{xcolor}" "\n"
        r"\usepackage{titlesec}" "\n"
        r"\usepackage{fancyhdr}" "\n"
        r"\usepackage{hyperref}" "\n"
        r"\usepackage{parskip}" "\n"
        "\n"
        r"% Warm Gold & Deep Slate Executive Palette (easy on the eyes, crisp in print)" "\n"
        r"\definecolor{GoldAccent}{HTML}{A6781E}" "\n"
        r"\definecolor{GoldSoft}{HTML}{FBF6EA}" "\n"
        r"\definecolor{SlateDark}{HTML}{1B2230}" "\n"
        r"\definecolor{SlateMuted}{HTML}{5A6578}" "\n"
        r"\definecolor{RuleGray}{HTML}{D8DCE3}" "\n"
        "\n"
        r"\hypersetup{colorlinks=true,linkcolor=GoldAccent,urlcolor=GoldAccent}" "\n"
        r"\titleformat{\section}{\large\bfseries\color{SlateDark}}{\color{GoldAccent}\thesection}{0.6em}{}[\color{GoldAccent}\titlerule]" "\n"
        r"\titleformat{\subsection}{\normalsize\bfseries\color{SlateDark}}{\color{GoldAccent}\thesubsection}{0.5em}{}" "\n"
        r"\titleformat{\subsubsection}{\small\bfseries\color{SlateMuted}}{\thesubsubsection}{0.5em}{}" "\n"
        "\n"
        r"\pagestyle{fancy}" "\n"
        r"\fancyhf{}" "\n"
        r"\lhead{\footnotesize\color{SlateMuted}\texttt{conv\_accel} --- CMPG307 VLSI}" "\n"
        f"\\rhead{{\\footnotesize\\color{{GoldAccent}}{clean_title}}}\n"
        r"\cfoot{\footnotesize\color{SlateMuted}Page \thepage}" "\n"
        r"\renewcommand{\headrulewidth}{0.4pt}" "\n"
        "\n"
        r"\begin{document}" "\n"
        r"\noindent\colorbox{SlateDark}{\parbox{\dimexpr\textwidth-2\fboxsep\relax}{%" "\n"
        r"  \vspace{6pt}" "\n"
        r"  {\footnotesize\color{GoldSoft}\texttt{CUFE $\cdot$ CMPG307 VLSI $\cdot$ SKY130A $\cdot$ LIBRELANE 3.0.14}}\\[4pt]" "\n"
        f"  {{\\Large\\bfseries\\color{{white}}{clean_title}}}\\\\[3pt]\n"
        f"  {{\\small\\color{{GoldSoft}}{subtitle}}}\n"
        r"  \vspace{6pt}" "\n"
        r"}}" "\n"
        r"\vspace{8pt}" "\n"
        r"\tableofcontents" "\n"
        r"\medskip{\color{RuleGray}\hrule}\medskip" "\n"
        "\n"
        f"{body}\n"
        "\n"
        r"\end{document}" "\n"
    )


def validate_tex(path, content):
    """Static syntax validator for generated LaTeX files."""
    errors = []
    # Strip verbatim blocks before brace/env checking
    no_verb = re.sub(r"\\begin\{verbatim\}.*?\\end\{verbatim\}", "", content, flags=re.S)

    # Check balanced environments
    stack = []
    for m in re.finditer(r"\\(begin|end)\{([^}]+)\}", no_verb):
        kind, env = m.group(1), m.group(2)
        if kind == "begin":
            stack.append(env)
        else:
            if not stack or stack[-1] != env:
                errors.append(f"Mismatched \\end{{{env}}} (stack={stack})")
            else:
                stack.pop()
    if stack:
        errors.append(f"Unclosed environments: {stack}")

    # Check non-ASCII left in file
    non_ascii = [ch for ch in content if ord(ch) >= 128]
    if non_ascii:
        errors.append(f"Non-ASCII characters found ({len(non_ascii)}): {sorted(set(non_ascii))[:5]}")

    # Check balanced unescaped braces
    cleaned = re.sub(r"\\[{}]", "", no_verb)
    depth = 0
    for ch in cleaned:
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth < 0:
                errors.append("Negative brace depth (extra '}')")
                break
    if depth != 0:
        errors.append(f"Unbalanced braces (final depth={depth})")

    return errors


def build_all():
    arch_tex_dir = os.path.join(DOCS, "architecture", "tex")
    jrn_tex_dir = os.path.join(DOCS, "journey", "tex")
    jrn_assets_dir = os.path.join(DOCS, "journey", "assets")
    os.makedirs(arch_tex_dir, exist_ok=True)
    os.makedirs(jrn_tex_dir, exist_ok=True)
    os.makedirs(jrn_assets_dir, exist_ok=True)

    generated = []
    all_errors = []

    # 1. Core design + architecture docs -> docs/architecture/tex/
    core_docs = [
        (os.path.join(DOCS, "design.md"), os.path.join(arch_tex_dir, "design.tex")),
        (os.path.join(DOCS, "architecture", "base_design.md"), os.path.join(arch_tex_dir, "base_design.tex")),
        (os.path.join(DOCS, "architecture", "optimizations.md"), os.path.join(arch_tex_dir, "optimizations.tex")),
        (os.path.join(DOCS, "architecture", "overlapped_design.md"), os.path.join(arch_tex_dir, "overlapped_design.tex")),
    ]
    for src, dst in core_docs:
        with open(src, "r", encoding="utf-8") as f:
            md = f.read()
        title, body = md_to_tex_body(md)
        tex = wrap_standalone_tex(title, body)
        with open(dst, "w", encoding="utf-8") as f:
            f.write(tex)
        errs = validate_tex(dst, tex)
        generated.append((dst, errs))
        all_errors.extend([(dst, e) for e in errs])

    # 2. Journey 5 stages (10 files) -> docs/journey/tex/ + master book + JS bundle
    stages = [
        {
            "id": "01",
            "short": "System Overview",
            "tagline": "Ports, 6 KB Memory Budget, Job Lifecycle & Structural Wiring",
            "modules": ["conv_accel.v", "files.f", "files_overlapped.f"],
            "flow_file": "01_system_overview_flow.md",
            "code_file": "01_system_overview_code.md",
            "qa": [
                ("Why 6 KB SRAM instead of using the full 8 KB budget?",
                 "1 KB kernel + 4 KB image (two 2 KB macros, 32 rows x 16 words each) + 1 KB ping-pong output = 6 KB, fitting full 64x64 images and double-buffered outputs with 2 KB margin."),
                ("Why is the vertical bus 24 bits wide?",
                 "Max possible sum is 16^2 x 255^2 = 0xFE0100 (< 2^24), so bits [23:16] never reach 8'hFF for any real sum, letting 8'hFF unambiguously tag kernel packets on the same bus."),
                ("Why is conv_accel.v kept as a thin structural wrapper?",
                 "Keeping only submodule wiring, hold_delay cells (u_hold_dly, u_rst_dly, u_rst_root), and the 5-bit self-clearing array_drain_cnt at top level keeps hierarchy clean for synthesis, protocol monitoring (tb_top_monitor.v), and simple Base vs. Overlapped switching.")
            ],
        },
        {
            "id": "02",
            "short": "Input Subsystem",
            "tagline": "Row Alignment, Zero-Arbiter Dual-Port Read & 2c Kernel Skew",
            "modules": ["input_loader.v", "kernel_sram.v", "image_sram.v", "image_reader.v", "row_feeder.v", "kernel_gate.v", "kernel_feeder.v"],
            "flow_file": "02_input_subsystem_flow.md",
            "code_file": "02_input_subsystem_code.md",
            "qa": [
                ("Why does image_reader need ZERO arbiter between 8 row lanes?",
                 "Every image row is word-aligned (16 words/row), C0 is a multiple of 8, and stream length L is padded to a multiple of 4. Lane r needs a word only when (t - r) mod 4 == 0, so at most 1 lane in rows 0..3 (Port A) and 1 in rows 4..7 (Port B) reads per cycle."),
                ("How do pixel and weight meet at the exact cycle in PE(r, c)?",
                 "Weight n enters col c at s+4+n+2c and drops r hops to s+4+n+r+2c. Pixel n+c enters row r at s+4+(n+c)+r and hops c times right to s+4+n+r+2c — exact match for all 64 PEs."),
                ("How was the 22.7 ns input_loader critical path fixed?",
                 "Precomputing row_words_m1, last_need, last_bmask, and k_words_m1 once on start_load (plus registering row_last_q) eliminated the runtime 7-bit (N - col) subtractor from in_ready.")
            ],
        },
        {
            "id": "03",
            "short": "Systolic Core & Arith",
            "tagline": "8x8 OS PEs, Self-Timed 4-Bit Director, Dadda CSA + Brent-Kung & Shared-Row ICG",
            "modules": ["pe.v", "systolic_array.v", "fast_arith.v", "clk_gate.v"],
            "flow_file": "03_systolic_core_flow.md",
            "code_file": "03_systolic_core_code.md",
            "qa": [
                ("Why are the kernel_gate seeds 1, 3, 5, 7, 1, 3, 5, 7?",
                 "For cols 0..3, 2c - seed(c) = -1, so all 4 columns drain row 7..0 in lockstep. For cols 4..7, 2c - seed(c) = +7, so they arrive at the bottom edge exactly 8 cycles later — zero gaps and zero collisions."),
                ("Why use a fused Dadda CSA + Brent-Kung MAC instead of pipelining the PE?",
                 "Fusing 8 partial products + 24-bit acc into a 4-stage 3:2 CSA tree + one 24-bit Brent-Kung adder (3.1x fewer prefix gates than Kogge-Stone) cuts critical path with ZERO extra pipeline FFs (saving 1,024 FFs across 64 PEs)."),
                ("Why use 8 shared per-row u_row_cg ICGs plus per-PE u_acc_cg (depth-1)?",
                 "Sharing reg_clk per row collapses 64 ICGs into 8 (cutting CTS roots from 153 to 97) while depth-1 per-PE u_acc_cg still gates acc off during every gap/drain cycle, yielding 11.67 mW Base typical power.")
            ],
        },
        {
            "id": "04",
            "short": "Output Pipeline",
            "tagline": "8->4 Mux Director, mux_q/scale_q, 2-Stage 33-Bit Scaler, Ping-Pong SRAM & 5-FIFO",
            "modules": ["mux_director.v", "scaler.v", "shifter.v", "output_stage.v", "output_sram.v", "output_streamer.v"],
            "flow_file": "04_output_pipeline_flow.md",
            "code_file": "04_output_pipeline_code.md",
            "qa": [
                ("Why must s1_scaled be 33 bits wide instead of 32?",
                 "At K=16, pixels=weights=255, M=255, s=31: acc*M = 0xFD02FE00 and bias = 0x40000000, summing to 0x1_3D02FE00 (33 bits!). Dropping bit [32] would output 0 instead of 2."),
                ("How does output_streamer handle arbitrary out_ready stalls and half-cycle SRAM reads?",
                 "A dedicated clock-gated st2_data flop captures rd_data with 0 muxes on the falling-edge half-cycle path, while the credit rule (count + st2_v + st1_v + rd_en <= 4) guarantees the 3 in-flight stages never overflow the 5-entry FIFO."),
                ("Why does output_sram reverse the 4 pixel bytes on write?",
                 "output_stage lane 3 holds the leftmost column (4*word+0) and lane 0 holds the rightmost (4*word+3); reversing bytes puts the first pixel in bits [7:0] per spec.")
            ],
        },
        {
            "id": "05",
            "short": "Controller & Overlap",
            "tagline": "Pass Overlap (GAP_END=10), Early Phase 3, Row Agg & OVERLAPPED Bonus",
            "modules": ["controller.v"],
            "flow_file": "05_controller_overlap_flow.md",
            "code_file": "05_controller_overlap_code.md",
            "qa": [
                ("Why is GAP_END = 10 the exact minimum spacing for Pass Overlap?",
                 "With registered start_pass, since_end >= 10 launches the next pass at E + 12, delivering its first weight to PE(r,c) at E + 16 + r + 2c — exactly 1 cycle after PE(r,c) drains. GAP_END = 9 fails with 48 monitor errors; 10 passes with 0."),
                ("How does Bottom-Row Aggregation avoid breaking word alignment?",
                 "Only full-width bottom tiles (bc < nb-1, sc = 8) are aggregated; each horizontal group shifts by 8 pixels = 2 full SRAM words (2*grp), preserving Port A/B conflict-free timing."),
                ("What is the exact difference between Base and +define+OVERLAPPED?",
                 "Base keeps ready = 1 ONLY while idle (5,465 FFs, 1.4587 mm^2, 11.67 mW, 2.052 uJ). OVERLAPPED adds 79 FFs (+0.48% area) to preload the next job into the freed 2 KB image unit and alternate kernel bank, saving 2.9%-26.3% batch cycles.")
            ],
        },
    ]

    master_sections = []
    js_stages = []

    for st in stages:
        flow_p = os.path.join(DOCS, "journey", st["flow_file"])
        code_p = os.path.join(DOCS, "journey", st["code_file"])
        with open(flow_p, "r", encoding="utf-8") as f:
            flow_md = f.read()
        with open(code_p, "r", encoding="utf-8") as f:
            code_md = f.read()

        for fname, md in [(st["flow_file"], flow_md), (st["code_file"], code_md)]:
            dst = os.path.join(jrn_tex_dir, fname.replace(".md", ".tex"))
            title, body = md_to_tex_body(md)
            tex = wrap_standalone_tex(title, body)
            with open(dst, "w", encoding="utf-8") as f:
                f.write(tex)
            errs = validate_tex(dst, tex)
            generated.append((dst, errs))
            all_errors.extend([(dst, e) for e in errs])

        _, flow_body = md_to_tex_body(flow_md, demote_headings=1)
        _, code_body = md_to_tex_body(code_md, demote_headings=1)
        master_sections.append(
            f"\\part{{Stage {st['id']}: {escape_tex_plain(st['short'])}}}\n"
            f"{flow_body}\n\\clearpage\n{code_body}\n\\clearpage\n"
        )

        js_stages.append({
            "id": st["id"],
            "short": st["short"],
            "tagline": st["tagline"],
            "modules": st["modules"],
            "flow_file": st["flow_file"],
            "code_file": st["code_file"],
            "flow_md": flow_md,
            "code_md": code_md,
            "qa": [{"q": q, "a": a} for q, a in st["qa"]],
        })

    # Master combined LaTeX book
    master_tex = wrap_standalone_tex(
        "conv_accel Guided Architecture & RTL Journey",
        "\n".join(master_sections),
        subtitle="CMPG307 --- VLSI Design (5-Stage Complete Reference)",
    )
    master_path = os.path.join(jrn_tex_dir, "journey_master.tex")
    with open(master_path, "w", encoding="utf-8") as f:
        f.write(master_tex)
    m_errs = validate_tex(master_path, master_tex)
    generated.append((master_path, m_errs))
    all_errors.extend([(master_path, e) for e in m_errs])

    # Load core architecture docs + shortcuts for quick-reference cards in the HTML hub
    arch_refs = []
    for title, sub, rel, pdf_rel in [
        ("Official Design Doc", "design.md — full rubric, FF map, waivers & PPA", "../design.md", "../architecture/pdf/design.pdf"),
        ("Base Architecture", "base_design.md — idle-only ready, 6 KB SRAM & timing", "../architecture/base_design.md", "../architecture/pdf/base_design.pdf"),
        ("Optimizations Catalog", "optimizations.md — O1..O10 cycle, clock & power gains", "../architecture/optimizations.md", "../architecture/pdf/optimizations.pdf"),
        ("Overlapped Bonus Spec", "overlapped_design.md — +define+OVERLAPPED multi-job", "../architecture/overlapped_design.md", "../architecture/pdf/overlapped_design.pdf"),
    ]:
        p = os.path.normpath(os.path.join(DOCS, "journey", rel))
        with open(p, "r", encoding="utf-8") as f:
            arch_refs.append({"title": title, "sub": sub, "rel": rel, "pdf": pdf_rel, "md": f.read()})

    shortcuts_md = ""
    sc_path = os.path.join(DOCS, "commands_shortcuts.md")
    if os.path.isfile(sc_path):
        with open(sc_path, "r", encoding="utf-8") as f:
            shortcuts_md = f.read()

    js_bundle = (
        "// Auto-generated by scripts/build_docs.py — do not edit manually.\n"
        "// Re-run `make docs` after editing any docs/journey/*.md or docs/architecture/*.md file.\n"
        "window.JOURNEY_DATA = "
        + json.dumps({"stages": js_stages, "arch_refs": arch_refs, "shortcuts_md": shortcuts_md}, ensure_ascii=False, indent=2)
        + ";\n"
    )
    js_path = os.path.join(jrn_assets_dir, "journey_data.js")
    with open(js_path, "w", encoding="utf-8") as f:
        f.write(js_bundle)

    print(f"Generated {len(generated)} LaTeX files + {os.path.relpath(js_path, REPO)}")
    for dst, errs in generated:
        status = "OK" if not errs else f"FAIL ({len(errs)})"
        print(f"  [{status}] {os.path.relpath(dst, REPO)}")
        for e in errs:
            print(f"         -> {e}")

    if all_errors:
        sys.exit(1)


if __name__ == "__main__":
    build_all()
