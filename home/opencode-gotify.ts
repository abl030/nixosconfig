// Phone ping when opencode is waiting for a person: a permission prompt or a
// question. Anything answered within the delay (auto-approved, or the person is
// at the keyboard) is not worth a ping. Installed by home/utils/common.nix.
import { spawn } from "node:child_process"

const DELAY_MS = 3000

export default {
  id: "gotify",
  async setup(ctx: any) {
    const controller = new AbortController()
    const waiting = new Map<string, ReturnType<typeof setTimeout>>()
    const ping = (cwd: string) => {
      const child = spawn("@notify@", ["input", "OpenCode"], { cwd, stdio: "ignore" })
      child.on("error", () => {})
      child.unref()
    }
    void (async () => {
      const types = ["permission.asked", "permission.replied", "form.created", "form.replied", "form.cancelled"]
      for await (const event of ctx.event.subscribe({ types, signal: controller.signal })) {
        // One copy of this plugin runs per open directory.
        const directory = event.location?.directory
        if (directory && directory !== ctx.location.directory) continue
        const data = event.data ?? {}
        const id = data.requestID ?? data.formID ?? data.id ?? data.form?.id
        clearTimeout(waiting.get(id))
        waiting.delete(id)
        if (event.type !== "permission.asked" && event.type !== "form.created") continue
        waiting.set(
          id,
          setTimeout(() => {
            waiting.delete(id)
            ping(ctx.location.directory)
          }, DELAY_MS),
        )
      }
    })().catch(() => {})
    return () => {
      controller.abort()
      for (const timer of waiting.values()) clearTimeout(timer)
    }
  },
}
