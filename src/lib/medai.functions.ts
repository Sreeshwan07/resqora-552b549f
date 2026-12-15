import { createServerFn } from "@tanstack/react-start";
import { z } from "zod";
import { requireSupabaseAuth } from "@/integrations/supabase/auth-middleware";
import type { MedAiAssessment } from "@/lib/medai.server";

const Input = z.object({
  language: z.enum(["en", "hi", "te"]),
  message: z.string().trim().min(1).max(4000),
  history: z
    .array(z.object({ role: z.enum(["user", "assistant"]), content: z.string().max(4000) }))
    .max(24)
    .default([]),
  imageDataUrl: z
    .string()
    .regex(
      /^data:image\/(jpeg|jpg|png|webp|heic);base64,[A-Za-z0-9+/=\s]+$/,
      "Unsupported image format",
    )
    .max(6_000_000)
    .nullish(),
  /** Only a yes/no: the medical profile itself is read on the server. */
  shareMedicalHistory: z.boolean().default(false),
});

/** Authenticated medical-assistant turn: triage, first aid and specialist advice. */
export const askMedAi = createServerFn({ method: "POST" })
  .middleware([requireSupabaseAuth])
  .inputValidator((input: unknown) => Input.parse(input))
  .handler(async ({ data, context }): Promise<MedAiAssessment> => {
    // Durable per-user quota (shared database limiter), checked before the AI call.
    const { guardPaidEndpoint } = await import("@/lib/paid-guard.server");
    await guardPaidEndpoint("askMedAi");
    const { runMedAi, profileMedicalContext } = await import("@/lib/medai.server");
    let medicalContext: string | null = null;
    if (data.shareMedicalHistory) {
      // Read from the signed-in user's own saved profile, never from the request.
      const { data: profile } = await context.supabase
        .from("profiles")
        .select("blood_group, allergies, medical_conditions, medications, date_of_birth, gender")
        .eq("id", context.userId)
        .maybeSingle();
      medicalContext = profileMedicalContext(profile);
    }
    return runMedAi({
      language: data.language,
      message: data.message,
      history: data.history,
      imageDataUrl: data.imageDataUrl,
      medicalContext,
    });
  });
