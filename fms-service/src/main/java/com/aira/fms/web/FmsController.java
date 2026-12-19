package com.aira.fms.web;

import com.aira.fms.service.*;
import java.io.IOException;
import java.util.*;
import org.springframework.http.*;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.security.oauth2.jwt.Jwt;
import org.springframework.web.bind.annotation.*;
import org.springframework.web.multipart.MultipartFile;

@RestController
@RequestMapping("/api/fms/v1")
public class FmsController {
    private final DocumentService docs;

    public FmsController(DocumentService docs) { this.docs = docs; }

    @PostMapping(value = "/me/documents", consumes = MediaType.MULTIPART_FORM_DATA_VALUE)
    public Map<String, Object> upload(@AuthenticationPrincipal Jwt jwt, @RequestParam String docType,
                                      @RequestParam(required = false) UUID documentId, @RequestPart MultipartFile file) throws IOException {
        return docs.upload(Actor.from(jwt), docType, documentId, file.getOriginalFilename(), file.getBytes());
    }

    @PostMapping("/me/documents/{documentId}/attach")
    public Map<String, Object> attach(@AuthenticationPrincipal Jwt jwt, @PathVariable UUID documentId) {
        return Map.of("linkId", docs.attach(Actor.from(jwt), documentId));
    }

    @GetMapping("/me/vault")
    public List<Map<String, Object>> vault(@AuthenticationPrincipal Jwt jwt) { return docs.vault(Actor.from(jwt)); }

    @GetMapping("/review-queue")
    public List<Map<String, Object>> queue(@AuthenticationPrincipal Jwt jwt, @RequestParam(required = false) String status) {
        return docs.reviewQueue(Actor.from(jwt), status);
    }

    @GetMapping("/document-links/{id}/view")
    public ResponseEntity<byte[]> view(@AuthenticationPrincipal Jwt jwt, @PathVariable UUID id) {
        var v = docs.view(Actor.from(jwt), id);
        return ResponseEntity.ok().contentType(MediaType.parseMediaType(v.contentType()))
            .header(HttpHeaders.CONTENT_DISPOSITION, "inline; filename=\"" + v.name() + "\"")
            .header(HttpHeaders.CACHE_CONTROL, "no-store").header("X-Content-Type-Options", "nosniff")
            .body(v.data());
    }

    @PostMapping("/document-links/{id}/approve")
    public Map<String, String> approve(@AuthenticationPrincipal Jwt jwt, @PathVariable UUID id) {
        docs.decide(Actor.from(jwt), id, true, null, null);
        return Map.of("status", "APPROVED");
    }

    public record Reject(String reasonCode, String comment) {}

    @PostMapping("/document-links/{id}/reject")
    public Map<String, String> reject(@AuthenticationPrincipal Jwt jwt, @PathVariable UUID id, @RequestBody Reject body) {
        docs.decide(Actor.from(jwt), id, false, body.reasonCode(), body.comment());
        return Map.of("status", "REJECTED");
    }

    @GetMapping("/document-links/{id}/history")
    public List<Map<String, Object>> history(@AuthenticationPrincipal Jwt jwt, @PathVariable UUID id) {
        return docs.history(Actor.from(jwt), id);
    }

    @ExceptionHandler(ClamAvClient.ScannerUnavailableException.class)
    public ResponseEntity<Map<String, String>> scannerDown() {
        return ResponseEntity.status(HttpStatus.SERVICE_UNAVAILABLE).body(Map.of("error", "scanner_unavailable"));
    }
}
