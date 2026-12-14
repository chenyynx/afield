function cleanLegalUrl(raw: string | undefined, fallback: string): string {
  const value = (raw ?? "").trim()
  if (!value) return fallback
  if (value.startsWith("/") && !value.startsWith("//")) return value
  if (/^https?:\/\//i.test(value)) return value
  return fallback
}

export const APP_CONFIG = {
  brandName: "Afield",
  description: "Local-first cross-device Agent Workbench with Orches (v1).",
  defaultLocale: "zh-CN" as "en" | "zh-CN",
  enableAdminConsole: true,
  cloudServerUrl:
    (process.env.NEXT_PUBLIC_AFIELD_CLOUD_URL ?? "https://afield.pipicore.cn/api/control")
      .trim()
      .replace(/\/+$/, "") || "https://afield.pipicore.cn/api/control",
  termsUrl: cleanLegalUrl(process.env.NEXT_PUBLIC_AFIELD_TERMS_URL, "/terms"),
  privacyUrl: cleanLegalUrl(process.env.NEXT_PUBLIC_AFIELD_PRIVACY_URL, "/privacy"),
} as const
