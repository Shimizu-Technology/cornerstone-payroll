# frozen_string_literal: true

class WebsiteStaticBundle
  # The bundle's stylesheet and form script (#989). Both are static apart
  # from the brand colors, which PageRenderer.site_colors has already checked
  # for 4.5:1 text contrast. The script only runs the forms: it posts JSON
  # without cookies to the endpoint in <meta name="website-form-endpoint">,
  # and on any failure shows the office's phone and email instead.
  module Assets
    module_function

    GA4 = <<~JS.freeze
      (function () {
        var script = document.currentScript;
        var id = script && script.dataset.gaId;
        if (!id || !/^G-[A-Z0-9]{6,14}$/.test(id)) return;
        window.dataLayer = window.dataLayer || [];
        function gtag() { window.dataLayer.push(arguments); }
        gtag('js', new Date());
        gtag('config', id, {
          allow_google_signals: false, allow_ad_personalization_signals: false,
          page_location: location.origin + location.pathname
        });
      }());
    JS

    TOURS = <<~CSS.freeze
      .hero{position:relative;isolation:isolate;color:white;padding:clamp(5rem,10vw,9rem) 0}
      .hero-grid{display:block}
      .hero-grid>div:first-child{max-width:42rem}
      .hero .visual,.hero:before{position:absolute;inset:0;z-index:-2}
      .hero .visual>*{height:100%;border-radius:0}
      .hero:before{content:"";z-index:-1;background:linear-gradient(100deg,rgba(4,21,38,.85),rgba(4,21,38,.62))}
      .hero h1,.hero h2{font-size:clamp(2.6rem,5.6vw,4.75rem);letter-spacing:-.045em;line-height:1.03;color:white}
      .hero .button-light{background:white;color:var(--ink)}
      .hero .button-outline{color:white;border-color:white}
      .hero .eyebrow{letter-spacing:.14em;text-transform:uppercase;font-size:.8rem}
      .cards{grid-template-columns:repeat(auto-fit,minmax(min(100%,19rem),1fr));gap:1.5rem;margin-top:2rem}
      .card,.team article,.gallery figure{overflow:hidden;border-radius:1rem;box-shadow:0 10px 30px #0f294215}
      .card{padding:1.5rem;border-top:0}
      .card .photo{max-width:none;width:calc(100% + 3rem);margin:-1.5rem -1.5rem 1.25rem;border-radius:0}
      .card strong{display:inline-block;padding:.25rem .75rem;border-radius:2rem;background:#f1f5f9;color:var(--text)}
      .card h3{font-size:1.35rem}
      .team{grid-template-columns:repeat(auto-fit,minmax(min(100%,19rem),1fr))}
      .team article{border-top:4px solid var(--accent)}
      .monogram{display:grid;place-items:center;background:var(--primary);color:var(--on-primary);width:4rem;height:4rem;border-radius:50%;font-size:1.75rem;font-weight:700;margin:1.25rem 0 0 1.25rem}
      .gallery .photo{border-radius:0}
      .gallery figcaption{padding:.8rem 1rem}
    CSS

    CUSTOM_NAVIGATION_CSS = <<~CSS.freeze
        .nav-wide{max-width:100%;min-width:0;overflow-x:auto}
        .nav-wide ul{flex-wrap:nowrap;white-space:nowrap}
        .site-footer nav{margin-top:1rem}
        @media (max-width:39.99rem){.site-footer nav ul{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:.5rem 1rem}}
    CSS

    def stylesheet(colors, format: FORMAT)
      <<~CSS
        :root{--primary:#{colors.primary};--on-primary:#{colors.on_primary};--ink:#{colors.ink};--accent:#{colors.accent};--text:#0f172a;--muted:#475569;--line:#e2e8f0;--bg:#ffffff;--soft:#f8fafc}
        *,*::before,*::after{box-sizing:border-box}
        html{-webkit-text-size-adjust:100%}
        body{margin:0;font-family:system-ui,-apple-system,"Segoe UI",Roboto,"Helvetica Neue",Arial,sans-serif;font-size:1.0625rem;line-height:1.6;color:var(--text);background:var(--bg);overflow-wrap:anywhere}
        img{max-width:100%;height:auto}
        a{color:var(--ink)}
        a:focus-visible,button:focus-visible,summary:focus-visible,input:focus-visible,select:focus-visible,textarea:focus-visible{outline:3px solid var(--accent);outline-offset:2px}
        .wrap{width:100%;max-width:72rem;margin:0 auto;padding:0 1rem}
        .skip-link{position:absolute;left:-999px;top:0;background:var(--bg);color:var(--ink);padding:.5rem 1rem;z-index:10}
        .skip-link:focus{left:1rem}
        .site-header{border-bottom:1px solid var(--line);background:var(--bg)}
        .header-row{display:flex;#{'flex-wrap:wrap;' unless format == 1}align-items:center;justify-content:space-between;gap:1rem;min-height:4rem}
        .brand{display:flex;align-items:center;gap:.75rem;text-decoration:none;color:var(--text);min-width:0}
        .brand-name{display:block;font-weight:700;font-size:1.125rem}
        .tagline{display:block;font-size:.875rem;color:var(--muted)}
        .logo{border-radius:.5rem;flex-shrink:0}
        nav ul{list-style:none;margin:0;padding:0;display:flex;flex-wrap:wrap;gap:.25rem 1rem}
        nav a{display:inline-flex;min-height:2.75rem;align-items:center;text-decoration:none;font-weight:600;color:var(--text)}
        nav a[aria-current="page"]{color:var(--ink);text-decoration:underline;text-underline-offset:.3em}
        #{CUSTOM_NAVIGATION_CSS unless format == 1}.nav-toggle{display:none}
        .nav-toggle summary{min-height:2.75rem;display:flex;align-items:center;cursor:pointer;font-weight:600;list-style:none;padding:0 .75rem;border:1px solid var(--line);border-radius:.5rem}
        .nav-toggle summary::-webkit-details-marker{display:none}
        .nav-toggle[open] nav{position:absolute;left:0;right:0;background:var(--bg);border-bottom:1px solid var(--line);padding:.5rem 1rem;z-index:5}
        .nav-toggle[open] ul{flex-direction:column}
        @media (max-width:47.99rem){.nav-wide{display:none}.nav-toggle{display:block}.site-header{position:relative}}
        .page-title{background:var(--soft);border-bottom:1px solid var(--line);padding:2.5rem 0}
        .page-title h1{margin:0;font-size:2rem;line-height:1.2}
        .hero{background:var(--primary);color:var(--on-primary);padding:3.5rem 0}
        .hero-grid{display:grid;gap:2rem;align-items:center}
        @media (min-width:64rem){.hero-grid{grid-template-columns:1.4fr 1fr}.hero{padding:5rem 0}}
        .hero h1,.hero h2{margin:.5rem 0 0;font-size:clamp(1.875rem,5vw,3rem);line-height:1.15}
        .hero a{color:inherit}
        .eyebrow{display:inline-block;margin:0;border:1px solid currentColor;border-radius:999px;padding:.25rem .75rem;font-size:.875rem;font-weight:600}
        .hero-sub{font-size:1.25rem;margin:1.25rem 0 0}
        .office-facts{list-style:none;margin:0;padding:1.5rem;border:1px solid currentColor;border-radius:1rem;display:grid;gap:.75rem}
        .actions{display:flex;flex-wrap:wrap;gap:.75rem;margin-top:2rem}
        .button{display:inline-flex;align-items:center;justify-content:center;min-height:2.75rem;padding:.625rem 1.25rem;border-radius:.5rem;font-weight:600;font-size:1rem;text-decoration:none;border:2px solid transparent;cursor:pointer;font-family:inherit}
        .button-primary{background:var(--primary);color:var(--on-primary)}
        .button-primary[disabled]{opacity:.7;cursor:progress}
        .hero .button-light,.banner .button-light{background:var(--on-primary);color:var(--primary)}
        .button-light{background:var(--primary);color:var(--on-primary)}
        .button-outline{border-color:currentColor;background:transparent}
        .section{padding:3rem 0}
        .section h2{font-size:1.75rem;line-height:1.25;margin:0 0 .75rem}
        .lead{font-size:1.125rem;color:var(--muted);margin:0 0 1.5rem;max-width:42rem}
        .prose{max-width:48rem}
        .cards{list-style:none;margin:0;padding:0;display:grid;gap:1rem;grid-template-columns:repeat(auto-fill,minmax(16rem,1fr))}
        .card{border:1px solid var(--line);border-top:3px solid var(--accent);border-radius:.75rem;padding:1.25rem;background:var(--bg);min-width:0}
        .card h3{margin:0 0 .5rem;font-size:1.125rem}
        .card p{margin:.5rem 0 0;color:var(--muted)}
        .badge{display:inline-block;font-size:.75rem;font-weight:700;text-transform:uppercase;letter-spacing:.04em;color:var(--ink);margin-bottom:.5rem}
        .faq{border-bottom:1px solid var(--line);padding:.75rem 0}
        .faq summary{cursor:pointer;font-weight:600;min-height:2.75rem;display:flex;align-items:center}
        .banner{background:var(--primary);color:var(--on-primary);border-radius:1rem;padding:2rem}
        .banner h2{color:inherit}
        .facts{list-style:none;margin:0 0 1rem;padding:0;display:grid;gap:.5rem}
        .fact-label{font-weight:600;margin-right:.25rem}
        .small{font-size:.875rem;color:var(--muted)}
        .form-wrap{max-width:48rem}
        .site-form{border:1px solid var(--line);border-radius:1rem;padding:1.25rem;background:var(--bg)}
        @media (min-width:40rem){.site-form{padding:2rem}}
        .notice{background:#fffbeb;border:1px solid #f59e0b;color:#78350f;border-radius:.75rem;padding:.75rem 1rem;margin:0 0 1rem}
        .grid{display:grid;gap:1.25rem}
        @media (min-width:40rem){.grid{grid-template-columns:1fr 1fr}.field.wide{grid-column:1/-1}}
        .field{min-width:0;border:0;margin:0;padding:0}
        .field label,.field legend{display:block;font-weight:600;font-size:.9375rem;margin-bottom:.375rem;padding:0}
        .optional{font-weight:400;color:var(--muted)}
        input[type=text],input[type=email],input[type=tel],select,textarea{width:100%;min-height:2.75rem;font:inherit;font-size:1rem;padding:.5rem .75rem;border:1px solid #94a3b8;border-radius:.5rem;background:#fff;color:var(--text)}
        [aria-invalid="true"]{border-color:#b91c1c}
        .field-error{color:#b91c1c;font-size:.875rem;margin:.25rem 0 0;min-height:0}
        .field-error:empty{display:none}
        .choices{display:flex;flex-wrap:wrap;gap:.5rem}
        .choice{display:inline-flex;align-items:center;gap:.5rem;min-height:2.75rem;border:1px solid var(--line);border-radius:.5rem;padding:0 .75rem;font-weight:400;cursor:pointer}
        .choice input{width:1.25rem;height:1.25rem;accent-color:var(--primary)}
        .hp{position:absolute;left:-10000px;width:1px;height:1px;overflow:hidden}
        .form-error{border:1px solid #cbd5e1;background:var(--soft);border-radius:.75rem;padding:1rem;margin:0 0 1rem}
        .form-success{border:1px solid #16a34a;background:#f0fdf4;color:#14532d;border-radius:1rem;padding:1.25rem}
        .no-js .site-form{display:none}
        .js .form-nojs{display:none}
        .site-footer{border-top:1px solid var(--line);background:var(--soft);padding:2.5rem 0;margin-top:2rem}
        .footer-name{font-weight:700;margin:0 0 .75rem}
        [hidden]{display:none !important}
        @media (prefers-reduced-motion:reduce){*{transition:none !important;animation:none !important;scroll-behavior:auto !important}}
      CSS
    end

    MEDIA = <<~CSS.freeze
      .hero-grid>*{min-width:0}
      .hero-grid>div>.office-facts{margin-top:2rem}
      @media(max-width:39.99rem){.hero .actions{flex-direction:column}}
      .visual,.gallery figure{margin:0;min-width:0}
      .visual{position:relative}
      .photo,.visual video{display:block;width:100%;aspect-ratio:16/10;object-fit:cover;border-radius:1rem}
      .visual video{position:absolute;inset:0;height:100%}
      @media (prefers-reduced-motion:reduce){.visual video{display:none}}
      .gallery{display:grid;gap:1.25rem;margin-top:2rem}
      @media (min-width:40rem){.gallery{grid-template-columns:repeat(2,minmax(0,1fr))}}
      @media (min-width:64rem){.gallery{grid-template-columns:repeat(3,minmax(0,1fr))}}
      .card .photo{margin-bottom:1rem}
      .embed{display:block;width:100%;border:0;aspect-ratio:16/9;margin:2rem 0 1rem;border-radius:1rem}
    CSS

    DIRECTORY = <<~CSS.freeze
      .team{display:grid;margin-top:1.5rem;gap:1.5rem;grid-template-columns:minmax(0,1fr)}
      @media(min-width:640px){.team{grid-template-columns:repeat(2,minmax(0,1fr))}}
      @media(min-width:1024px){.team{grid-template-columns:repeat(3,minmax(0,1fr))}}
      .team article{border:1px solid #cbd5e1;border-radius:1rem;overflow:hidden;overflow-wrap:anywhere;background:white;color:#0f172a}
      .team .featured{box-shadow:0 0 0 2px var(--primary)}
      .team article .photo{width:100%;height:auto;aspect-ratio:4/3;object-fit:cover;object-position:top;border-radius:0}
      .team article div{padding:1.25rem}
      .team h3,.team p{margin:0}
      .team h3{font-size:1.25rem;line-height:1.4}
      .team article div>*+*{margin-top:.25rem}
      .team small{font-size:.75rem;text-transform:uppercase;letter-spacing:.08em}
      .social{display:flex;flex-wrap:wrap;gap:1rem;margin:1rem 0}
      .social a{display:inline-flex;align-items:center;gap:.4rem;overflow-wrap:anywhere}
      .site-form select{display:block;width:100%;padding:.75rem;border:1px solid #64748b;border-radius:.5rem;background:white;color:#0f172a}
    CSS

    SCRIPT = <<~JS.freeze
      (function () {
        'use strict';
        var root = document.documentElement;
        root.className = root.className.replace(/(^|\\s)no-js(\\s|$)/, '$1js$2');
        var meta = document.querySelector('meta[name="website-form-endpoint"]');
        var endpoint = meta ? meta.getAttribute('content') : '';
        var EMAIL = /^[^@\\s<>]{1,64}@[^@\\s<>]{1,255}\\.[a-z]{2,63}$/i;
        var PHONE = /^\\+?[0-9 ().-]{7,40}$/;
        var REQUIRED = { contact: ['name', 'email', 'message'], interest: ['name', 'email'], business_tax_inquiry: ['name', 'email', 'business_name'] };
        var TOO_LONG = 'Your message is too long to send. Shorten it and try again.';
        var SEND_TIMEOUT_MS = 15000;

        function show(el, visible) { if (el) { if (visible) { el.removeAttribute('hidden'); } else { el.setAttribute('hidden', ''); } } }

        function setErrors(form, errors) {
          var first = null;
          Array.prototype.forEach.call(form.querySelectorAll('[data-error-for]'), function (slot) {
            var name = slot.getAttribute('data-error-for');
            var message = errors[name] || '';
            slot.textContent = message;
            var input = form.querySelector('[name="' + name + '"]');
            if (input) {
              if (message) { input.setAttribute('aria-invalid', 'true'); } else { input.removeAttribute('aria-invalid'); }
              if (message && !first) { first = input; }
            }
          });
          if (first) { first.focus(); }
        }

        function collect(form) {
          var values = { form_kind: form.getAttribute('data-form-kind'), source_path: window.location.pathname };
          Array.prototype.forEach.call(form.elements, function (el) {
            if (!el.name || el.disabled) { return; }
            if (el.name === 'services') {
              if (el.checked) { (values.services = values.services || []).push(el.value); }
              return;
            }
            if ((el.type === 'radio' || el.type === 'checkbox') && !el.checked) { return; }
            var value = String(el.value || '').trim();
            if (value) { values[el.name] = value; }
          });
          return values;
        }

        function validate(kind, values) {
          var errors = {};
          (REQUIRED[kind] || ['name', 'email']).forEach(function (field) {
            if (!values[field]) { errors[field] = 'This field is required.'; }
          });
          if (values.email && !EMAIL.test(values.email)) { errors.email = 'Enter an email address like name@example.com.'; }
          if (values.phone && !PHONE.test(values.phone)) { errors.phone = 'Enter a phone number using digits, spaces, or dashes.'; }
          if ((values.message || '').length > 5000) { errors.message = 'Keep this under 5000 characters.'; }
          return errors;
        }

        function wire(form) {
          var section = form.parentNode;
          var unavailable = form.querySelector('[data-state="unavailable"]');
          var received = section.querySelector('[data-state="received"]');
          var button = form.querySelector('button[type="submit"]');
          var sending = false;

          function fail() {
            show(unavailable, true);
            if (unavailable) { unavailable.focus(); }
          }

          form.addEventListener('submit', function (event) {
            event.preventDefault();
            if (sending) { return; }
            var values = collect(form);
            var errors = validate(values.form_kind, values);
            setErrors(form, errors);
            if (Object.keys(errors).length > 0) { return; }
            show(unavailable, false);
            if (!endpoint || !window.fetch) { fail(); return; }
            sending = true;
            if (button) { button.disabled = true; }
            // A stalled API gives up after SEND_TIMEOUT_MS and shows the office's
            // contact details, so the button never stays disabled.
            var controller = window.AbortController ? new window.AbortController() : null;
            var timer = window.setTimeout(function () { if (controller) { controller.abort(); } }, SEND_TIMEOUT_MS);
            var request = window.fetch(endpoint, {
              method: 'POST',
              credentials: 'omit',
              headers: { 'Content-Type': 'application/json', Accept: 'application/json' },
              body: JSON.stringify(values),
              signal: controller ? controller.signal : undefined
            });
            var deadline = new Promise(function (_, reject) {
              window.setTimeout(function () { reject(new Error('timeout')); }, SEND_TIMEOUT_MS + 1000);
            });
            Promise.race([request, deadline]).then(function (response) {
              return response.json().catch(function () { return null; }).then(function (body) {
                if (response.status === 201) {
                  show(form, false);
                  show(received, true);
                  show(received && received.querySelector('[data-sensitive-note]'), !!(body && body.sensitive_data_removed === true));
                  if (received) { received.focus(); }
                } else if (response.status === 413) {
                  setErrors(form, { message: TOO_LONG });
                } else if (response.status === 422 && body && body.errors && typeof body.errors === 'object') {
                  setErrors(form, body.errors);
                } else {
                  fail();
                }
              });
            }).catch(fail).then(function () {
              window.clearTimeout(timer);
              sending = false;
              if (button) { button.disabled = false; }
            });
          });
        }

        Array.prototype.forEach.call(document.querySelectorAll('form[data-form-kind]'), wire);
      })();
    JS
  end
end
