/// Fork-local provider customisation. Not intended for upstream.
///
/// `SettingsProvider` filters upstream's built-in provider list through this
/// allowlist, and the provider pages follow `isBuiltInProvider`. Upstream's
/// entries stay untouched to keep sync conflicts small, and providers it adds
/// later stay hidden until they are listed below.
library;

/// Built-in providers this fork keeps in the provider list.
///
/// Display order is not set here — it follows upstream's list and is
/// reorderable on the providers page.
const kForkBuiltInProviderAllowlist = <String>{
  'OpenAI',
  'Gemini',
  'Claude',
  'Grok',
  'DeepSeek',
  'OpenRouter',
};

/// Whether startup seeds provider configs.
///
/// Upstream seeds KelivoIN / SiliconFlow / AIhubmix on first launch and
/// re-adds Sean AI on every launch that lacks it. This fork keeps none of
/// them, so seeding would only recreate hidden or deleted providers.
const kForkSeedsBuiltInProviders = false;
