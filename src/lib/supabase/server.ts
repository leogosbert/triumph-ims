import { createServerClient, type CookieOptions } from "@supabase/ssr";
import { cookies } from "next/headers";
import { fetchAllRows } from "./allRows";
import { SUPABASE_ANON_KEY, SUPABASE_URL } from "./env";
import { demoCookieOptions } from "@/demoBridge/demoConfig";

/**
 * Supabase client for server components, server actions and route handlers.
 * It acts as the signed-in user, so the database security rules always apply.
 */
export async function createClient() {
  const cookieStore = await cookies();
  return createServerClient(SUPABASE_URL, SUPABASE_ANON_KEY, {
    global: { fetch: fetchAllRows },
    cookieOptions: demoCookieOptions(),
    cookies: {
      getAll() {
        return cookieStore.getAll();
      },
      setAll(cookiesToSet: { name: string; value: string; options: CookieOptions }[]) {
        try {
          cookiesToSet.forEach(({ name, value, options }) => cookieStore.set(name, value, options));
        } catch {
          // Called from a server component, where cookies are read-only.
          // The middleware refreshes the session, so this is safe to ignore.
        }
      },
    },
  });
}
