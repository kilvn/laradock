import { readFileSync } from "node:fs"

/**
 * 全局宪法 + 配套规范常驻注入（Multica daemon 容器版）。
 *
 * 兼容 opencode V1/V2 两种插件加载器：
 * - V1（daemon 当前 1.19.6 走 file:// server 加载器）：要求 default export 带 server()，
 *   返回 hooks；用 experimental.chat.system.transform 把规则文本 push 进 system: string[]。
 * - V2 用户级插件：读 default export 的 id + setup(ctx)，用 ctx.session.hook("context")
 *   把规则文本 push 进 event.system: {type,text}[]。
 * 只影响本次请求、不写入持久历史，压缩永远动不了它。
 *
 * 容器版差异：只注入私人宪法两份（constitution / dev-standards）；
 * 路径为容器内 multica 用户的 user-level 配置目录。
 */

const RULE_FILES = [
  { path: "/home/multica/.config/opencode/rules/constitution.md", tag: "constitution" },
  { path: "/home/multica/.config/opencode/rules/dev-standards.md", tag: "dev-standards" },
  { path: "/home/multica/.config/opencode/rules/project-facts.md", tag: "project-facts" },
]

function loadRules() {
  return RULE_FILES.map(({ path, tag }) => {
    try {
      const text = readFileSync(path, "utf8").trim()
      return text ? `<${tag}>\n${text}\n</${tag}>` : ""
    } catch {
      // 文件缺失或不可读时静默跳过该文件，绝不阻断会话
      return ""
    }
  })
    .filter(Boolean)
    .join("\n\n")
}

export default {
  id: "kilvn.constitution",
  // V1 server plugin 入口（opencode 1.19.6 file:// 加载器要求存在 server()）
  async server() {
    const rules = loadRules()
    return {
      "experimental.chat.system.transform": async (input, output) => {
        if (rules) output.system.push(rules)
      },
    }
  },
  // V2 用户级插件入口；未来自建实例 opencode 升级到 V2 加载器后走这条
  async setup(ctx) {
    const rules = loadRules()
    if (!rules) return
    await ctx.session.hook("context", (event) => {
      event.system.push({ type: "text", text: rules })
    })
  },
}
