package main

import (
	"strings"
	"testing"
)

func TestSecLangControlLiterals(t *testing.T) {
	rules := []string{
		`SecRule REQUEST_URI "@streq ctl:ruleEngine=Off" "id:10010,phase:1,pass,log,msg:'example,ctl:responseBodyAccess=Off'"`,
		`SecRule ARGS:ctl:requestBodyLimit=10 "@streq \"ctl:auditEngine=On\"" "id:10011,phase:1,pass,nolog"`,
		`SecAction "id:10012,phase:1,pass,msg:'operator\'s note,ctl:debugLogLevel=9',logdata:ctl:requestBodyAccess=Off"`,
		`SecAction "id:10013,phase:1,pass,msg:literal\,ctl:auditEngine=On,ctl:ruleRemoveByMsg=ctl:ruleEngine=Off"`,
		`SecRuleUpdateActionById 10012 "msg:'literal,ctl:ruleEngine=Off'"`,
		"SecDataset words `\nSecRuleEngine Off\nSecAction \"ctl:auditEngine=On\"\n`",
	}
	got, err := customDirectives(rules)
	if err != nil || got != strings.Join(rules, "\n") {
		t.Fatalf("literal rule data changed or refused: %q, %v", got, err)
	}
	if _, err := compile(policy{Mode: "detect", BeforeCRS: rules}); err != nil {
		t.Fatalf("compile literal rule data: %v", err)
	}
}

func TestSecLangManagedControlActions(t *testing.T) {
	for _, rule := range []string{
		`SecAction "id:10001,phase:1,ctl:'ruleEngine=Off',pass"`,
		`SecAction 'id:10001,phase:1,ctl:responseBodyAccess=Off,pass'`,
		`SecAction "id:10001,phase:1,ctl:"requestBodyLimit=1",pass"`,
		`SecRule REQUEST_URI "@streq \"literal\"" "id:10001,phase:1,msg:'a,b',CTL:requestBodyAccess=Off,pass"`,
		`SecRule REQUEST_URI "@streq marker""id:10001,phase:1,ctl:ruleEngine=Off,pass"`,
		"SecRule REQUEST_URI \"@rx literal\\\\\" \\\n# joined action list\n \"id:10001,phase:1,ct\\\n  l:auditLogParts=J,pass\"",
		`SecDefaultAction "phase:1,pass,ctl:debugLogLevel=9"`,
		`SecRuleUpdateActionById 10001 "pass,ctl:auditEngine=On"`,
	} {
		if _, err := customDirectives([]string{rule}); err == nil {
			t.Errorf("accepted managed ctl action in %q", rule)
		}
	}
}

func TestResponseMediaTypeDirective(t *testing.T) {
	rule := `SecRule RESPONSE_HEADERS:Content-Type "@contains Mixed/Case" "id:10002,phase:3,log,pass"`
	got, err := customDirectives([]string{
		rule,
		"SecResponseBodyMimeType Application/JSON \\\n# keep source lines\n Application/Vnd.Example+JSON;profile=Upper/Case",
	})
	want := rule + "\n\n# keep source lines\nSecResponseBodyMimeType application/json application/vnd.example+json;profile=Upper/Case"
	if err != nil || got != want {
		t.Fatalf("canonical response MIME types: got %q, %v; want %q", got, err, want)
	}
}
