import { createServerFn } from "@tanstack/react-start";
import { z } from "zod";
import { requireSupabaseAuth } from "@/integrations/supabase/auth-middleware";

/**
 * Permanently deletes an account. The caller's admin role is verified server-side
 * against user_roles using the request's bearer token, so hiding the menu item is
 * never the only protection.
 */
export const deleteUserAccount = createServerFn({ method: "POST" })
  .middleware([requireSupabaseAuth])
  .inputValidator((data) => z.object({ userId: z.string().uuid() }).parse(data))
  .handler(async ({ data, context }) => {
    const { data: role, error } = await context.supabase
      .from("user_roles")
      .select("role")
      .eq("user_id", context.userId)
      .eq("role", "admin")
      .maybeSingle();
    if (error) throw new Error("Could not verify administrator access.");
    if (!role) throw new Error("Administrator role required");
    if (data.userId === context.userId) throw new Error("You cannot delete your own account");

    const { supabaseAdmin } = await import("@/integrations/supabase/client.server");
    const result = await supabaseAdmin.auth.admin.deleteUser(data.userId);
    if (result.error) {
      // Provider detail stays in the server log only.
      console.error("[admin] account deletion failed", result.error.status);
      throw new Error("The account could not be deleted.");
    }
    return { ok: true as const };
  });
