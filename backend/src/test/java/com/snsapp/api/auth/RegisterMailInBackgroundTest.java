package com.snsapp.api.auth;

import com.snsapp.api.ApiTestSupport;
import com.snsapp.api.common.ApiException;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.mockito.ArgumentCaptor;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.webmvc.test.autoconfigure.AutoConfigureMockMvc;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.test.context.bean.override.mockito.MockitoBean;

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
import static org.mockito.Mockito.doNothing;
import static org.mockito.Mockito.doThrow;
import static org.mockito.Mockito.timeout;
import static org.mockito.Mockito.verify;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;

/**
 * 新規登録は、確認メールを送り終わるのを待たずに応答する(Gmail とのやり取りの分、登録が遅くなっていた)。
 * 本番と同じく別のスレッドで送るので、テスト全体をトランザクションで包まない
 */
@SpringBootTest(properties = {"app.email-verification.required=true", "app.mail.background=true"})
@AutoConfigureMockMvc
class RegisterMailInBackgroundTest extends ApiTestSupport {

    @MockitoBean
    private VerificationMailer mailer;

    @Autowired
    private JdbcTemplate jdbc;

    private final String username = newUsername();
    private final String email = username + "@example.com";

    @AfterEach
    void cleanUp() {
        jdbc.update("delete from users where username = ?", username);
    }

    private int status(String path, Object body) throws Exception {
        return perform(json(post(path), body)).getResponse().getStatus();
    }

    /** count 通目までのメールを待って、最後のリンクのトークンを返す */
    private String tokenSent(int count) {
        ArgumentCaptor<String> link = ArgumentCaptor.forClass(String.class);
        verify(mailer, timeout(5000).times(count)).send(eq(email), link.capture());
        String last = link.getAllValues().getLast();
        return last.substring(last.indexOf('=') + 1);
    }

    @Test
    void registrationDoesNotWaitForTheMail() throws Exception {
        CountDownLatch gmail = new CountDownLatch(1);
        doAnswer(call -> gmail.await(30, TimeUnit.SECONDS)).when(mailer).send(eq(email), any());
        ExecutorService browser = Executors.newSingleThreadExecutor();
        try {
            Future<Integer> response = browser.submit(() -> status("/api/auth/register", registerParams(username)));
            // Gmail が応答しない間でも、登録は終わる
            assertEquals(201, response.get(10, TimeUnit.SECONDS));
        } finally {
            gmail.countDown();
            browser.shutdown();
        }

        assertEquals(204, status("/api/auth/verify-email", Map.of("token", tokenSent(1))));
        assertEquals(200, status("/api/auth/login", Map.of("email", email, "password", PASSWORD)));
    }

    @Test
    void aFailedMailCanBeSentAgain() throws Exception {
        doThrow(ApiException.serviceUnavailable("送れません")).when(mailer).send(eq(email), any());
        assertEquals(201, status("/api/auth/register", registerParams(username)));
        tokenSent(1);

        doNothing().when(mailer).send(eq(email), any());
        assertEquals(204, status("/api/auth/resend-verification", Map.of("email", email)));
        assertEquals(204, status("/api/auth/verify-email", Map.of("token", tokenSent(2))));
    }
}
