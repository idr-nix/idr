pkg:
pkg.overrideAttrs (old: {
  passthru =
    old.passthru
    // {
      frontend = old.passthru.frontend.overrideAttrs (frontend: {
        postPatch =
          frontend.postPatch
          + ''
            cd src/app/login
            substituteInPlace login.ts --replace-fail 'this.service = service;' '
              this.service = service;
              let started = false;
              effect(() => {
                const app = this.socialApps().find(a => a.provider === "idr");
                if (app && !started && !this.requiresMFA() &&
                    !this.activatedRoute.snapshot.queryParamMap.has("socialLoginError")) {
                  started = true;
                  this.onSocialApp(app);
                }
              });'
            sed -i '/<form /,/<\/form>/d; /<div class="sign-up">/,/^        <\/div>/d; /@if (socialApps.length)/,/^          }/d' login.html
            cd ../../..
          '';
      });
    };
})
