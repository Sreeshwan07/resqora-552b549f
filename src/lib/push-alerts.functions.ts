import { createServerFn } from "@tanstack/react-start";
import { getRequest } from "@tanstack/react-start/server";
import { z } from "zod";
import { requireSupabaseAuth } from "@/integrations/supabase/auth-middleware";

const Input = z.object({
  kind: z.enum(["sos", "guardian", "tracking", "resolved"]),
  emergencyId: z.string().uuid(),
  personName: z.string().trim().max(120).default("A RESQORA user"),
  detail: z.string().trim().max(300).nullish(),
  guardianUrl: z.string().trim().max(500).nullish(),
});

/**
 * Sends a real FCM push about an emergency to the owner's registered devices.
 * The caller must be signed in and must own the emergency.
 */
export const sendEmergencyPush = createServerFn({ method: "POST" })
  .middleware([requireSupabaseAuth])
  .inputValidator((input: unknown) => Input.parse(input))
  .handler(async ({ data, context }) => {
    const { data: emergency, error } = await context.supabase
      .from("emergencies")
      .select("id, user_id")
      .eq("id", data.emergencyId)
      .maybeSingle();
    if (error) throw new Error("Could not read the emergency session.");
    if (!emergency || emergency.user_id !== context.userId) {
      throw new Response("Forbidden", { status: 403 });
    }

    const { buildEmergencyPush } = await import("@/lib/push-messages");
    const { sendPushToUser } = await import("@/lib/push.server");
    // A push opens its link when tapped, so only this app's own guardian or
    // tracking pages for this emergency are accepted; anything else is dropped.
    const { safeTrackingUrl } = await import("@/lib/emergency-email.server");
    const request = getRequest();
    const host = request.headers.get("x-forwarded-host") ?? request.headers.get("host");
    const origins = [
      new URL(request.url).origin,
      host ? `https://${host}` : null,
      process.env["PUBLIC_APP_URL"]?.trim().replace(/\/$/, "") || null,
    ].filter((o): o is string => Boolean(o));
    let guardianUrl: string | null = null;
    for (const origin of origins) {
      guardianUrl = safeTrackingUrl(data.guardianUrl ?? undefined, data.emergencyId, origin);
      if (guardianUrl) break;
    }
    const message = buildEmergencyPush({
      kind: data.kind,
      emergencyId: data.emergencyId,
      personName: data.personName,
      detail: data.detail ?? null,
      guardianUrl,
    });
    return sendPushToUser(context.userId, message);
  });
