import { readFileSync } from "node:fs"

/**
 * 全局宪法 + 配套规范常驻注入（Multica daemon 容器版）。
 *
 * OpenCode V2 的 AGENTS.md 是「会话历史里的一条 instruction 消息」，会被压缩折叠；
 * Magic Context 接管压缩后不识别 instruction 条目，长对话里规则会逐渐失效。
 *
 * 这里用 session.hook("context") 在每次模型请求前把规则文件 push 进 system：
 * 只影响本次请求，不写入持久历史，因此压缩永远动不了它。
 *
 * 容器版差异：只注入私人宪法两份（constitution / dev-standards），
 * 不注入 boyu 专属的 inboyu-rules；路径改为容器内 multica 用户的 user-level 配置目录。
 */

const RULE_FILES = [
  { path: "/home/multica/.config/opencode/rules/constitution.md", tag: "constitution" },
  { path: "/home/multica/.config/opencode/rules/dev-standards.md", tag: "dev-standards" },
]

export default {
  id: "kilvn.constitution",
  async setup(ctx) {
    await ctx.session.hook("context", (event) => {
      for (const { path, tag } of RULE_FILES) {
        let text = ""
        try {
          text = readFileSync(path, "utf8").trim()
        } catch {
          // 文件缺失或不可读时静默跳过该文件，绝不阻断会话
          continue
        }
        if (!text) continue
        event.system.push({ type: "text", text: `<${tag}>\n${text}\n</${tag}>` })
      }
    })
  },
}
