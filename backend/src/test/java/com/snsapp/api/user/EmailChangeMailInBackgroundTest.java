package com.snsapp.api.user;

import com.snsapp.api.ApiTestSupport;
import com.snsapp.api.auth.CurrentUser;
import com.snsapp.api.auth.VerificationMailer;
import jakarta.servlet.http.Cookie;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.mockito.ArgumentCaptor;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.webmvc.test.autoconfigure.AutoConfigureMockMvc;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.test.context.bean.override.mockito.MockitoBean;
import org.springframework.test.web.servlet.MvcResult;

import java.util.Map;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.ArgumentMatchers.eq;
import static org.mockito.Mockito.doAnswer;
import static org.mockito.Mockito.timeout;
import static org.mockito.Mockito.verify;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.put;

/**
 * メールアドレスの変更も、確認メールを送り終わるのを待たずに応答する。
 * 本番と同じく別のスレッドで送るので、テスト全体をトランザクションで包まない
 */
@SpringBootTest(properties = {"app.email-verification.required=true", "app.mail.background=true"})
@AutoConfigureMockMvc
class EmailChangeMailInBackgroundTest extends ApiTestSupport {

    @MockitoBean
    private VerificationMailer mailer;

    @Autowired
    private JdbcTemplate jdbc;

    private final String username = newUsername();
    private final String email = username + "@example.com";
    private final String newEmail = newUsername() + "@example.com";

    @AfterEach
    void cleanUp() {
        jdbc.update("delete from users where username = ?", username);
    }

    /** to に送った count 通目までのメールを待って、最後のリンクのトークンを返す */
    private String tokenSentTo(String to, int count) {
        ArgumentCaptor<String> link = ArgumentCaptor.forClass(String.class);
        verify(mailer, timeout(5000).times(count)).send(eq(to), link.capture());
        String last = link.getAllValues().getLast();
        return last.substring(last.indexOf('=') + 1);
    }

    private int verifyToken(String token) throws Exception {
        return perform(json(post("/api/auth/verify-email"), Map.of("token", token))).getResponse().getStatus();
    }

    @Test
    void changingTheAddressDoesNotWaitForTheMail() throws Exception {
        assertEquals(201, perform(json(post("/api/auth/register"), registerParams(username))).getResponse().getStatus());
        assertEquals(204, verifyToken(tokenSentTo(email, 1)));
        Cookie session = login(username);

        CountDownLatch gmail = new CountDownLatch(1);
        doAnswer(call -> gmail.await(30, TimeUnit.SECONDS)).when(mailer).send(eq(newEmail), any());
        ExecutorService browser = Executors.newSingleThreadExecutor();
        try {
            Future<MvcResult> response = browser.submit(() -> perform(json(put("/api/users/me"),
                    Map.of("email", newEmail, "currentPassword", PASSWORD)).cookie(session)));
            // Gmail が応答しない間でも、変更の受け付けは終わる。アドレスはリンクを開くまで変わらない
            MvcResult result = response.get(10, TimeUnit.SECONDS);
            assertEquals(200, result.getResponse().getStatus());
            assertEquals(email, body(result).get("email").asString());
        } finally {
            gmail.countDown();
            browser.shutdown();
        }

        assertEquals(204, verifyToken(tokenSentTo(newEmail, 1)));
        MvcResult me = perform(get("/api/auth/me").cookie(new Cookie(CurrentUser.COOKIE_NAME, session.getValue())));
        assertEquals(newEmail, body(me).get("email").asString());
    }
}
