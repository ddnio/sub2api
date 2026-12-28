package service

import (
	"context"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/Wei-Shaw/sub2api/internal/config"
	"github.com/gin-gonic/gin"
	"github.com/stretchr/testify/require"
	"github.com/tidwall/gjson"
)

func TestNanaFoxMediaRollout(t *testing.T) {
	cfg := &config.Config{}
	cfg.Gateway.DisableImage8K = true
	cfg.Gateway.DisableVideoRead = true
	cfg.Gateway.CodexVideoReadBridgeEnabled = true
	svc := &OpenAIGatewayService{cfg: cfg}
	account := &Account{Platform: PlatformOpenAI, Type: AccountTypeAPIKey, Extra: map[string]any{"codex_video_read_bridge": true}}
	key := &APIKey{Group: &Group{Platform: PlatformOpenAI}}
	require.False(t, svc.IsCodexVideoReadBridgeEnabled(context.Background(), account, key))
	require.False(t, svc.IsCodexVideoReadBridgeEnabledForAPIKey(context.Background(), key))
	require.Equal(t, "video_read_bridge_disabled", openAIVideoReadAccountBridgeVetoReason(context.Background(), svc, nil, account))
	require.True(t, GeminiRequests8K([]byte(`{"generationConfig":{"imageConfig":{"imageSize":"8K"}}}`)))
	require.True(t, GeminiRequests8K([]byte(`{"generation_config":{"image_config":{"image_size":"7680x4320"}}}`)))
	require.False(t, GeminiRequests8K([]byte(`{"generationConfig":{"imageConfig":{"imageSize":"4K"}}}`)))
	c, _ := gin.CreateTestContext(httptest.NewRecorder())
	c.Request = httptest.NewRequest(http.MethodPost, "/v1/images/generations", nil)
	c.Request.Header.Set("Content-Type", "application/json")
	_, err := svc.ParseOpenAIImagesRequest(c, []byte(`{"model":"gpt-image-1","prompt":"test","size":"8192x8192"}`))
	require.ErrorContains(t, err, "8K image generation is not enabled")
	_, err = svc.ParseOpenAIImagesRequest(c, []byte(`{"model":"gpt-image-1","prompt":"test","size":"1024x1024"}`))
	require.NoError(t, err)
	require.True(t, OpenAIRequests8K([]byte(`{"tools":[{"type":"image_generation","size":"2K"},{"type":"image_generation","size":"8K"}]}`)))
	require.True(t, OpenAIRequests8K([]byte(`{"size":"8192x8192"}`)))
	require.False(t, OpenAIRequests8K([]byte(`{"tools":[{"type":"function","size":"8K"}]}`)))
	tier := "8K"
	counts := map[string]int{"4K": 2, "8K": 1}
	capLegacyImageTier(&tier, counts)
	require.Equal(t, "4K", tier)
	require.Equal(t, map[string]int{"4K": 3}, counts)
}

func TestNanaFoxClaudeSamplingAndRouting(t *testing.T) {
	for _, model := range []string{"claude-opus-4-7", "claude-opus-4-8", "claude-opus-5-5", "claude-opus-5-6", "claude-sonnet-5-6"} {
		out, _ := normalizeClaudeOAuthRequestBody([]byte(`{"messages":[]}`), model, claudeOAuthNormalizeOptions{})
		require.False(t, gjson.GetBytes(out, "temperature").Exists(), model)
	}
	out, _ := normalizeClaudeOAuthRequestBody([]byte(`{"temperature":1,"top_p":0.5,"top_k":2}`), "claude-opus-4-7", claudeOAuthNormalizeOptions{})
	for _, key := range []string{"temperature", "top_p", "top_k"} {
		require.False(t, gjson.GetBytes(out, key).Exists())
	}
	model := "claude-opus-5-6"
	acc := &Account{Platform: PlatformAnthropic, Credentials: map[string]any{"model_mapping": map[string]any{"claude/" + model: model}}}
	require.False(t, acc.IsModelSupported(model))
	require.True(t, acc.IsModelSupported("claude/"+model))
	acc.Credentials["model_mapping"] = map[string]any{model: "claude/" + model}
	require.True(t, acc.IsModelSupported(model))
	require.Equal(t, "claude/"+model, acc.GetMappedModel(model))
}
