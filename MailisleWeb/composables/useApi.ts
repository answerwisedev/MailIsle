export function useApiBase(): string {
  const config = useRuntimeConfig()
  const raw = import.meta.server
    ? (config.apiServerBase || config.public.apiBase)
    : config.public.apiBase
  return String(raw || '').replace(/\/+$/, '')
}

export function useApiFetch<T>(path: string, options: Parameters<typeof $fetch<T>>[1] = {}) {
  const base = useApiBase()
  const normalizedPath = path.startsWith('/') ? path : `/${path}`
  return $fetch<T>(`${base}${normalizedPath}`, options)
}
