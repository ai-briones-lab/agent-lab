// Local commands of the control room: /lab-status and /lab-logs run "./lab status" and
// "./lab logs" and show the output as the command's own, so the prompt never reaches the
// model and uses no usage. "./lab control" loads this plugin (CLAUDE_CODE_PLUGIN_DIRS).
//
// A plugin command runs without any permission check: the allow/ask/deny list does not
// apply here. Only "./lab" commands that change nothing belong in COMMANDS.
import type { Register } from 'claude-code'

const COMMANDS: Record<string, { sub: string; description: string; hint: string }> = {
  'lab-status': { sub: 'status', description: './lab status (local, no model call)', hint: '[project]' },
  'lab-logs': { sub: 'logs', description: './lab logs (local, no model call)', hint: '<project> [agent] [-n 40]' },
}

export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    for (const [name, c] of Object.entries(COMMANDS)) {
      // Where the stub skill of the same name exists (.claude/skills/<name>), the name is
      // taken and this is refused: the skill is then the entry in the / menu, and the
      // command.run hook below still answers in its place.
      try {
        await $.command.register({ name, description: c.description, argumentHint: c.hint, immediate: true })
      } catch {}
    }
    return next(e)
  })

  for (const [name, c] of Object.entries(COMMANDS)) {
    on('command.run', { command: name }, async ($, e) => {
      // Arguments are split on spaces and passed as they are: no shell, no expansion.
      const argv = e.args.split(/\s+/).filter(Boolean)
      const ran = await $.process.run(['./lab', c.sub, ...argv], { timeoutMs: 120000 })
      let text = (ran.stdout + ran.stderr).trimEnd() || '(no output)'
      if (ran.exitCode !== 0) text += `\n(/${name} ended with exit code ${ran.exitCode})`
      // A code block keeps the columns of the output in the app; the engine puts the
      // plugin's name before the text, so the block starts on a line of its own.
      return { text: '\n```\n' + text + '\n```', isTextDisplayOnly: true }
    })
  }
}
