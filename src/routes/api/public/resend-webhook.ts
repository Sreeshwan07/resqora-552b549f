/**
 * Resend delivery webhook. Only this endpoint, after verifying the provider's
 * signature, may mark an emergency email "delivered" or "failed".
 */
import { createFileRoute } from "@tanstack/react-router";
import { z } from "zod";

const Event = z.object({
  type: z.string().max(60),
  data: z.object({ email_id: z.string().min(8).max(80) }).passthrough(),
});

export const Route = createFileRoute("/api/public/resend-webhook")({
  server: {
    handlers: {
      POST: async ({ request }) => {
        const secret = process.env["RESEND_WEBHOOK_SECRET"]?.trim();
        if (!secret) return new Response("Email webhook is not configured", { status: 503 });
        const raw = await request.text();
        if (raw.length > 64_000) return new Response("too large", { status: 413 });
        const { verifyResendWebhook, mapResendEvent } = await import(
          "@/lib/email-provider.server"
        );
        const ok = verifyResendWebhook({
          raw,
          id: request.headers.get("svix-id"),
          timestamp: request.headers.get("svix-timestamp"),
          signature: request.headers.get("svix-signature"),
          secret,
        });
        if (!ok) return new Response("invalid signature", { status: 401 });

        let parsed: z.infer<typeof Event>;
        try {
          parsed = Event.parse(JSON.parse(raw));
        } catch {
          return new Response("invalid payload", { status: 400 });
        }
        const state = mapResendEvent(parsed.type);
        if (!state) return new Response(null, { status: 204 });

        const { supabaseAdmin } = await import("@/integrations/supabase/client.server");
        const now = new Date().toISOString();
        // Replays are harmless: the update is idempotent, and a late bounce
        // never overwrites a confirmed delivery (and vice versa).
        const query = supabaseAdmin
          .from("emergency_alert_deliveries")
          .update(
            state === "delivered"
              ? { status: "delivered", delivered_at: now, error: null }
              : { status: "failed", failed_at: now, error: `Email ${parsed.type.slice(6)}.` },
          )
          .eq("provider_message_id", parsed.data.email_id)
          .eq("channel", "email")
          .eq("status", "sent");
        const { error } = await query;
        if (error) {
          console.error("[email] webhook update failed", error.code);
          return new Response("processing failed", { status: 500 });
        }
        return new Response(null, { status: 204 });
      },
    },
  },
});
