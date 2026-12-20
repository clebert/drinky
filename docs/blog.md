# Add a blog post

1. Copy a post directory from `www/blog/` to `www/blog/<slug>/`. Use lowercase words and hyphens for
   the slug.
2. In `index.html`, replace the article, title, author, date and description. Update the matching
   metadata in `<head>`.
3. Set the canonical URL and `og:url` to `https://drinky.dev/blog/<slug>/`.
4. Copy a `post-preview` entry in `www/blog/index.html`. Put the newest post first.
5. Link the title to `<slug>/`. Copy the byline and use the description as the preview.
6. Serve `www/` as the site root. Check the links from the homepage to the post and back.
7. Run `sh scripts/check.sh`.

GitHub Pages publishes `www/` directly when a push to `main` changes the site. No blog build is
necessary.
