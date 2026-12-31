# Gem Patch Points

Some gems choose how to behave by checking `RUBY_ENGINE`, and treat an engine they don't recognize as unsafe.
ZRuby reports `RUBY_ENGINE == "zruby"`, so those gems take their slowest or most conservative path, and sometimes a broken one.

ZRuby doesn't change `RUBY_ENGINE` to get around this.
Instead it patches the specific gem as it loads, so only that gem changes its mind and every other gem still sees `"zruby"`.

## How it works

`RubyVM::FeatureLoader.finish` runs after a file loaded by `require` or `require_relative` (and so by `autoload`) has finished running its body.
It calls `RubyVM::FeatureLoader.after_load(path)` with the file's absolute path, which matches the end of the path and runs the patch for it:

```ruby
# src/builtin/require.rb
def self.after_load(path)
  concurrent_on_cruby if path.end_with?("/concurrent/utility/engine.rb")
end
```

A patch runs once per file, since a file is only required once.
It runs after the file has been added to `$LOADED_FEATURES`, but before `require` returns, so the code that required the file hasn't run any further yet.

Files run with `load` don't go through `finish`, so they're never patched.

## Current patches

| Gem | File | Patch | Why |
|---|---|---|---|
| concurrent-ruby | `concurrent/utility/engine.rb` | `Concurrent::Utility::EngineDetector#on_cruby?` returns `true` | concurrent-ruby picks `Concurrent::Map`'s backend, its locks and its memory barrier by `on_cruby?` as each of its files loads. For an engine it doesn't know, it warns "Possibly unsupported Ruby implementation" and uses `SynchronizedMapBackend`, which deadlocks when a `Concurrent::Map` default proc uses the map, as Active Support's do ([#372](https://github.com/tenderlove/zruby/issues/372)). ZRuby's threads are green threads (see [Threads](../README.md#threads)), so they make the same guarantees as threads under a GVL, and the GVL-based implementations are correct here. |

## Adding a patch

A patch is worth adding when all of these hold:

1. The gem branches on `RUBY_ENGINE` (or something derived from it), and the branch it takes on ZRuby is wrong or needlessly slow.
2. ZRuby really does provide what the other branch assumes. Telling a gem it's on another engine only helps when that's true for the code it will run.
3. There's a seam: one file that defines the check and doesn't use it, loaded before anything that does. Patching that file's method afterwards changes every later answer. If the check runs in the same file that defines it, it has already run by the time the patch does.
4. Fixing the gem upstream isn't enough on its own, or would take a release ZRuby users don't have yet.

Then:

1. Add a method to `RubyVM::FeatureLoader` in `src/builtin/require.rb` that applies the patch.
   Guard it with `defined?` on the constant it patches, so a different file that happens to share the path does nothing.
2. Call it from `after_load`, matching a suffix specific enough to include the gem's own directory (`"/concurrent/utility/engine.rb"`, not `"/engine.rb"`).
3. Add a row to the table above.
4. Add a test under `test/ruby/library/<gem>/`.
   Tests can't depend on the real gem being installed, so write a small file with the same path and the same shape as the gem's, require it in a child `zruby` with `-I`, and check the result.
   Also check that a file with a similar path from another gem is left alone.
   `test/ruby/library/concurrent_ruby/test_engine.rb` does both.

Every `require` calls `after_load`, so keep it to `end_with?` checks and do the real work only when one matches.
