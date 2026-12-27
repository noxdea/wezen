# Changelog

## 0.1.3 - 2026-12-28

- Choose colors for each frame with `palette: :adaptive` in `GIF.encode`, which gave the same result as `:global`.
- Store only the pixels that changed in APNG frames. A recording whose cursor and clock change in opposite corners takes 99 KB instead of 815 KB.
- Compress gradients and photographs in PNG and APNG files as differences between rows. A shader preview takes 10 KB instead of 190 KB.
- Encode GIF frames that change little about three times as fast.

## 0.1.2 - 2026-12-24

- Add `:marker` events and `idle_time_limit:` to asciinema casts.
- Accept raw terminal bytes in casts: join characters split across events and replace invalid bytes instead of raising.
- Build GIF palettes from every color instead of sampled pixels, and stop spending entries on duplicates of the most common color.
- Erase GIF pixels that become transparent.
- Shrink GIF frame differences by leaving out unchanged pixels inside the changed rectangle.
- Keep the total duration when rounding GIF delays and in `Animation#drop_to`.
- Play GIFs `loop` times, as APNG does, instead of once more.
- Fix Bayer dithering that darkened images and shifted between frame rectangles.
- Fix APNG delays above 65.535 seconds that wrapped to a shorter time.
- Store changed rectangles for translucent APNG frames instead of complete frames.
- Weight colors by alpha in `Image.scale` so transparent pixels no longer tint edges.
- Raise `ArgumentError` for GIF dimensions or palettes the format cannot store.
- Speed up GIF encoding, change detection, scaling, and tolerant coalescing.

## 0.1.1 - 2026-09-21

- Optimize large GIF quantization and frame-difference encoding.

## 0.1.0 - 2026-09-20

- Initial release.
