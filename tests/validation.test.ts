import { describe, expect, it } from "vitest";
import {
  isValidEmail,
  isValidMobile,
  isValidName,
  mobileSchema,
  normalizeMobile,
} from "@/lib/validation";

describe("emergency contact validation", () => {
  it("accepts Indian mobiles starting 6-9, with or without +91", () => {
    expect(isValidMobile("9876543210")).toBe(true);
    expect(normalizeMobile("+91 98765 43210")).toBe("9876543210");
    expect(mobileSchema.safeParse("6123456789").success).toBe(true);
  });
  it("rejects short, long, and 0-5 leading numbers", () => {
    for (const bad of ["12345", "5876543210", "98765432101", "abcdefghij", ""]) {
      expect(isValidMobile(bad), bad).toBe(false);
    }
  });
  it("validates names and emails", () => {
    expect(isValidName("Asha Rao")).toBe(true);
    expect(isValidName("<script>")).toBe(false);
    expect(isValidEmail("a@b.co")).toBe(true);
    expect(isValidEmail("a@b")).toBe(false);
  });
});
