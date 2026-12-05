import Foundation

/// Prompt marks for the terminal pane (OSC 133: prompt, command, output, exit
/// status; OSC 7: current folder), as iTerm2 and VS Code add them. Your own
/// startup files still run first, unchanged; Files only appends two hooks.
/// fish 4 sends these marks by itself; other shells run without them.
enum ShellIntegration {
    static let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("org.mmga.Files/shell-integration")

    static func prepare(shell: String, environment: inout [String: String], args: inout [String]) {
        let name = (shell as NSString).lastPathComponent
        do {
            switch name {
            case "zsh":
                let dir = directory.appendingPathComponent("zsh")
                try write(zshFiles, to: dir)
                // zsh reads its startup files from $ZDOTDIR: ours load yours, then add the marks.
                environment["MMGA_USER_ZDOTDIR"] = environment["ZDOTDIR"] ?? NSHomeDirectory()
                environment["ZDOTDIR"] = dir.path
            case "bash":
                let dir = directory.appendingPathComponent("bash")
                try write(["bashrc": bashrc], to: dir)
                args = ["--init-file", dir.appendingPathComponent("bashrc").path]
            default:
                break
            }
        } catch {
            NSLog("Files: shell integration unavailable: \(error)")
        }
    }

    private static func write(_ files: [String: String], to dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (name, text) in files {
            let url = dir.appendingPathComponent(name)
            if (try? String(contentsOf: url, encoding: .utf8)) != text { try text.write(to: url, atomically: true, encoding: .utf8) }
        }
    }

    // Each file sources the user's own copy with ZDOTDIR pointing at their
    // directory, then points it back at ours for the next file. The last file
    // zsh reads restores ZDOTDIR for good.
    private static func zshStage(_ name: String, last: String = "") -> String {
        """
        # Files shell integration: run your own \(name), then continue.
        ZDOTDIR="$MMGA_USER_ZDOTDIR"
        [[ -f "$ZDOTDIR/\(name)" ]] && source "$ZDOTDIR/\(name)"
        MMGA_USER_ZDOTDIR="$ZDOTDIR"
        ZDOTDIR="${MMGA_FILES_ZDOTDIR:-$ZDOTDIR}"
        \(last)
        """
    }

    private static let zshHooks = #"""
    # Prompt marks (OSC 133) and the current folder (OSC 7) for Files' terminal.
    __mmga_precmd() {
        local ret=$?
        [[ -n "$__mmga_running" ]] && printf '\e]133;D;%s\a' "$ret"
        __mmga_running=
        printf '\e]7;file://%s%s\a' "${HOST}" "${PWD}"
        printf '\e]133;A\a'
    }
    __mmga_preexec() {
        printf '\e]133;C\a'
        __mmga_running=1
    }
    autoload -Uz add-zsh-hook
    add-zsh-hook precmd __mmga_precmd
    add-zsh-hook preexec __mmga_preexec
    """#

    private static let restore = """
    ZDOTDIR="$MMGA_USER_ZDOTDIR"
    unset MMGA_USER_ZDOTDIR MMGA_FILES_ZDOTDIR
    """

    private static var zshFiles: [String: String] {
        [
            ".zshenv": """
            MMGA_FILES_ZDOTDIR="$ZDOTDIR"
            \(zshStage(".zshenv"))
            """,
            ".zprofile": zshStage(".zprofile"),
            ".zshrc": zshStage(".zshrc", last: zshHooks + "\n[[ -o login ]] || { \(restore.replacingOccurrences(of: "\n", with: "; ")); }"),
            ".zlogin": zshStage(".zlogin", last: restore),
        ]
    }

    private static let bashrc = #"""
    # Files shell integration: start like a login shell, then add prompt marks.
    [ -f /etc/profile ] && . /etc/profile
    if [ -f ~/.bash_profile ]; then . ~/.bash_profile
    elif [ -f ~/.bash_login ]; then . ~/.bash_login
    elif [ -f ~/.profile ]; then . ~/.profile
    fi
    __mmga_precmd() {
        local ret=$?
        [ -n "$__mmga_running" ] && printf '\e]133;D;%s\a' "$ret"
        __mmga_running=
        printf '\e]7;file://%s%s\a' "$HOSTNAME" "$PWD"
        printf '\e]133;A\a'
    }
    __mmga_preexec() {
        [ -n "$COMP_LINE" ] && return
        [ "$BASH_COMMAND" = "$PROMPT_COMMAND" ] && return
        [ -n "$__mmga_running" ] && return
        case "$BASH_COMMAND" in __mmga_precmd*) return ;; esac
        printf '\e]133;C\a'
        __mmga_running=1
    }
    PROMPT_COMMAND="__mmga_precmd${PROMPT_COMMAND:+; $PROMPT_COMMAND}"
    trap '__mmga_preexec' DEBUG
    """#
}
