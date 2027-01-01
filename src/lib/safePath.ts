/**
 * Where a form asks to come back to: only a path inside this app. Browsers read "//site" and "/\\site" as
 * another website, so both are refused, and so is anything outside `inside` when it is given.
 */
export function safePath(path: string, fallback: string, inside = "/"): string {
  return path.startsWith(inside) && path.startsWith("/") && !/^\/[\\/]/.test(path) && !/[\r\n\t]/.test(path) ? path : fallback;
}
