import { describe, expect, it } from "vitest"

import { formatCliLoginCommand } from "@/lib/cli-commands"

describe("formatCliLoginCommand", () => {
  it("omits --server for official cloud and empty values, and strips /api/control for self-hosted", () => {
    expect(formatCliLoginCommand("afield-connector", null)).toBe("afield-connector login")
    expect(formatCliLoginCommand("afield-connector", "")).toBe("afield-connector login")
    expect(
      formatCliLoginCommand("afield-connector", "https://afield.pipicore.cn/api/control")
    ).toBe("afield-connector login")
    expect(formatCliLoginCommand("orches", "https://afield.pipicore.cn/")).toBe(
      "orches login"
    )
    expect(
      formatCliLoginCommand("afield-connector", "https://afield.company.local/api/control")
    ).toBe("afield-connector login --server https://afield.company.local")
    expect(
      formatCliLoginCommand("orches", "https://afield.company.local/api/control/")
    ).toBe("orches login --server https://afield.company.local")
    expect(
      formatCliLoginCommand("afield-connector", "http://localhost:8000/custom/api/")
    ).toBe("afield-connector login --server http://localhost:8000/custom/api")
  })
})
