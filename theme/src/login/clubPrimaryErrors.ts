// The error codes of the SPI's sky-club-primary page (ClubPrimaryChange in spi/: the code's problems of
// SignInPersonalEmail.Problem and choice_unavailable): each becomes one sentence; anything else is
// shown as no error at all.
export const clubPrimaryErrors = [
  "invalid_address",
  "own_address",
  "email_school_domain",
  "email_club_domain",
  "email_taken",
  "rate_limited",
  "email_not_sent",
  "malformed_code",
  "wrong_code",
  "code_expired",
  "too_many_tries",
  "choice_unavailable"
] as const;

export type ClubPrimaryError = (typeof clubPrimaryErrors)[number];

export function toClubPrimaryError(value: string | undefined): ClubPrimaryError | undefined {
  return (clubPrimaryErrors as readonly string[]).includes(value ?? "") ? (value as ClubPrimaryError) : undefined;
}
