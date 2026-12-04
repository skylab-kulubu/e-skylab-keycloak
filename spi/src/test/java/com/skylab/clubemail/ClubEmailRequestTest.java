package com.skylab.clubemail;

import org.junit.jupiter.api.Test;

import java.util.List;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

class ClubEmailRequestTest {

    @Test
    void aPutBodyNamesOneClubEmailWhichIsStoredInLowercase() {
        assertEquals("ada.lovelace@yildizskylab.com",
                ClubEmailRequest.putAddress("{\"address\":\"ada.lovelace@yildizskylab.com\"}"));
        assertEquals("ada.lovelace@yildizskylab.com",
                ClubEmailRequest.putAddress("{\"address\":\" Ada.Lovelace@YildizSkyLab.COM \"}"),
                "case does not matter; the stored value is lowercase");
    }

    @Test
    void aMalformedBodyIsAnInvalidRequestAndNeverEchoed() {
        for (String body : List.of("", " ", "null", "[]", "\"ada@yildizskylab.com\"", "{", "{}",
                "{\"address\":null}", "{\"address\":42}", "{\"address\":[\"ada@yildizskylab.com\"]}",
                "{\"address\":\"ada@yildizskylab.com\",\"sub\":\"x\"}",
                "{\"address\":\"" + "a".repeat(1100) + "@yildizskylab.com\"}")) {
            ClubEmailProblem problem = assertThrows(ClubEmailProblem.Raised.class,
                    () -> ClubEmailRequest.putAddress(body), body).problem();
            assertEquals("invalid_request", problem.code(), body);
            assertFalse(problem.body().contains("@"), "the problem never carries the address");
        }
        assertEquals("invalid_request", assertThrows(ClubEmailProblem.Raised.class,
                () -> ClubEmailRequest.putAddress(null)).problem().code());
    }

    // ortak-kutu 29/30: the domain is compared in ASCII; a look-alike, a subdomain or another domain is no Club e-mail.
    @Test
    void anAddressThatIsNotAClubEmailIsAnInvalidAddress() {
        for (String address : List.of(
                "ada@example.com",
                "ada@mail.yildizskylab.com",
                "ada@yildizskylab.com.tr",
                "ada@ｙildizskylab.com",
                "ada@yıldızskylab.com",
                "ada@yildizskylab。com",
                "ada​@yildizskylab.com",
                "adı@yildizskylab.com",
                "ada@@yildizskylab.com",
                "ada@b@yildizskylab.com",
                "@yildizskylab.com",
                "ada yildiz@yildizskylab.com",
                "a".repeat(65) + "@yildizskylab.com",
                "yildizskylab.com")) {
            ClubEmailProblem problem = assertThrows(ClubEmailProblem.Raised.class,
                    () -> ClubEmailRequest.putAddress("{\"address\":\"" + address + "\"}"), address).problem();
            assertEquals("invalid_address", problem.code(), address);
            assertEquals(422, problem.status(), address);
        }
    }

    @Test
    void checkIsTrueFalseOrAbsent() {
        assertFalse(ClubEmailRequest.check(null));
        assertFalse(ClubEmailRequest.check("false"));
        assertTrue(ClubEmailRequest.check("true"));
        for (String value : List.of("", "1", "yes", "TRUE", "true ")) {
            assertEquals("invalid_request", assertThrows(ClubEmailProblem.Raised.class,
                    () -> ClubEmailRequest.check(value), value).problem().code());
        }
    }

    @Test
    void aRemovalNamesTheAddressItRemoves() {
        assertEquals("Ada@YildizSkyLab.com", ClubEmailRequest.removalAddress(" Ada@YildizSkyLab.com "),
                "compared ignoring case later; not validated, so a stray stored value can be removed too");
        assertEquals("stray@example.com", ClubEmailRequest.removalAddress("stray@example.com"));
        for (String value : List.of("", "  ", "a\nb@yildizskylab.com", "a".repeat(321))) {
            assertEquals("invalid_request", assertThrows(ClubEmailProblem.Raised.class,
                    () -> ClubEmailRequest.removalAddress(value), value).problem().code());
        }
        assertEquals("invalid_request", assertThrows(ClubEmailProblem.Raised.class,
                () -> ClubEmailRequest.removalAddress(null)).problem().code());
    }

    @Test
    void aPageStartsAtFirstAndHoldsAtMostFiveHundred() {
        assertEquals(0, ClubEmailRequest.first(null));
        assertEquals(200, ClubEmailRequest.first("200"));
        assertEquals(100, ClubEmailRequest.max(null));
        assertEquals(1, ClubEmailRequest.max("1"));
        assertEquals(500, ClubEmailRequest.max("500"));
        for (String value : List.of("-1", "x", "", "1.5", "99999999")) {
            assertEquals("invalid_request", assertThrows(ClubEmailProblem.Raised.class,
                    () -> ClubEmailRequest.first(value), value).problem().code());
        }
        for (String value : List.of("0", "501", "-5", "ten")) {
            assertEquals("invalid_request", assertThrows(ClubEmailProblem.Raised.class,
                    () -> ClubEmailRequest.max(value), value).problem().code());
        }
    }
}
