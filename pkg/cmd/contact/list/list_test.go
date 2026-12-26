package list

import (
	"encoding/json"
	"fmt"
	"net/http"
	"sync/atomic"
	"testing"

	"github.com/matsuzj/zuora-cli/pkg/cmd/factory"
	"github.com/matsuzj/zuora-cli/pkg/cmdtest"
	"github.com/spf13/cobra"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func newCmd(f *factory.Factory) *cobra.Command { return NewCmdList(f) }

func TestContactList_RejectsStrayArg(t *testing.T) {
	// contact list filters via flags and takes no positional args; a stray
	// positional must be rejected (cobra.NoArgs), not silently ignored.
	_, _, err := cmdtest.Run(t, "contact", newCmd, nil, "contact", "list", "stray", "--account-id", "acct-123")
	require.Error(t, err)
	assert.Contains(t, err.Error(), `unknown command "stray"`)
}

func TestContactList_Success(t *testing.T) {
	handler := cmdtest.OK(t, "POST", "/v1/action/query", map[string]interface{}{
		"records": []map[string]interface{}{
			{"Id": "c-1", "FirstName": "John", "LastName": "Doe", "WorkEmail": "j@example.com"},
		},
		"size": 1,
	})

	stdout, _, err := cmdtest.Run(t, "contact", newCmd, handler, "contact", "list", "--account-id", "acct-123")
	require.NoError(t, err)
	assert.Contains(t, stdout, "John")
	assert.Contains(t, stdout, "Doe")
	assert.Contains(t, stdout, "j@example.com")
}

func TestContactList_RejectsZOQLInjection(t *testing.T) {
	// A crafted --account-id must be rejected BEFORE any query is sent. The nil
	// handler means reaching the API yields a connection error, not "invalid
	// --account-id" — so the message assert confirms the *validation* rejected it.
	for _, bad := range []string{
		`x' OR '1'='1`,
		`x' OR Id != '`,
		`acct'; DELETE FROM Contact WHERE Id != '`,
		`has space`,
		`quote'inside`,
	} {
		_, _, err := cmdtest.Run(t, "contact", newCmd, nil, "contact", "list", "--account-id", bad)
		require.Error(t, err, "account-id %q must be rejected", bad)
		assert.Contains(t, err.Error(), "invalid --account-id", "must fail validation, not reach the API: %q", bad)
	}
}

func TestContactList_Pagination(t *testing.T) {
	// ZOQLPages asserts the query -> queryMore path/locator contract and that
	// exactly two pages are fetched.
	handler := cmdtest.ZOQLPages(t,
		[]map[string]interface{}{{"Id": "c-1", "FirstName": "Page1", "LastName": "User", "WorkEmail": "p1@example.com"}},
		[]map[string]interface{}{{"Id": "c-2", "FirstName": "Page2", "LastName": "User", "WorkEmail": "p2@example.com"}},
	)

	stdout, _, err := cmdtest.Run(t, "contact", newCmd, handler, "contact", "list", "--account-id", "acct-123")
	require.NoError(t, err)
	assert.Contains(t, stdout, "Page1")
	assert.Contains(t, stdout, "Page2")
}

func TestContactList_Pagination_JSON(t *testing.T) {
	handler := cmdtest.ZOQLPages(t,
		[]map[string]interface{}{{"Id": "c-1", "FirstName": "A", "LastName": "B", "WorkEmail": "a@b.com"}},
		[]map[string]interface{}{{"Id": "c-2", "FirstName": "C", "LastName": "D", "WorkEmail": "c@d.com"}},
	)

	stdout, _, err := cmdtest.Run(t, "contact", newCmd, handler, "contact", "list", "--account-id", "acct-123", "--json")
	require.NoError(t, err)
	// JSON output should contain both records
	assert.Contains(t, stdout, "c-1")
	assert.Contains(t, stdout, "c-2")
}

// endlessPages serves done:false forever; locator picks the queryLocator for
// the n-th response (1-based). Requests past stopAt end the pagination, so a
// missing guard fails the test instead of hanging it.
func endlessPages(calls *atomic.Int64, stopAt int64, locator func(n int64) string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		n := calls.Add(1)
		_ = json.NewEncoder(w).Encode(map[string]interface{}{
			"records":      []map[string]interface{}{{"Id": "c-1"}},
			"size":         1,
			"done":         n > stopAt,
			"queryLocator": locator(n),
		})
	}
}

func TestContactList_RepeatedLocatorErrors(t *testing.T) {
	cases := []struct {
		name      string
		period    int64
		wantCalls int64
	}{
		{"same locator returned again", 1, 2},
		{"two locators alternating", 2, 3},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			var calls atomic.Int64
			handler := endlessPages(&calls, 10, func(n int64) string {
				return fmt.Sprintf("loc-%d", n%tc.period)
			})
			stdout, _, err := cmdtest.Run(t, "contact", newCmd, handler, "contact", "list", "--account-id", "acct-123", "--json")
			require.Error(t, err)
			assert.Contains(t, err.Error(), "repeated queryLocator")
			assert.Empty(t, stdout, "an incomplete result must not reach stdout")
			assert.Equal(t, tc.wantCalls, calls.Load())
		})
	}
}

func TestContactList_PageLimitErrors(t *testing.T) {
	var calls atomic.Int64
	handler := endlessPages(&calls, maxQueryPages+10, func(n int64) string {
		return fmt.Sprintf("loc-%d", n)
	})
	stdout, _, err := cmdtest.Run(t, "contact", newCmd, handler, "contact", "list", "--account-id", "acct-123", "--json")
	require.Error(t, err)
	assert.Contains(t, err.Error(), "pagination limit reached")
	assert.Empty(t, stdout, "an incomplete result must not reach stdout")
	assert.Equal(t, int64(maxQueryPages), calls.Load())
}

// TestContactList_SuccessFalse_IsError pins that an action/query returning
// HTTP 200 with {"success":false} (e.g. invalid ZOQL) surfaces as an error
// rather than silently printing zero contacts. Guards the WithCheckSuccess wiring.
func TestContactList_SuccessFalse_IsError(t *testing.T) {
	handler := cmdtest.Reasons(t, "INVALID_FIELD", "invalid query")

	_, _, err := cmdtest.Run(t, "contact", newCmd, handler, "contact", "list", "--account-id", "acct-123")
	require.Error(t, err, "success:false from action/query must surface as an error")
	assert.Contains(t, err.Error(), "invalid query")
}

func TestContactList_RequiresAccountID(t *testing.T) {
	_, _, err := cmdtest.Run(t, "contact", newCmd, nil, "contact", "list")
	assert.Error(t, err)
	assert.Contains(t, err.Error(), `required flag(s) "account-id" not set`)
}

// TestEscapeZOQLString pins the belt-and-suspenders escaping that backs up
// accountIDPattern: backslashes must be escaped before quotes, or an input
// ending in `\` would neutralize the escaped quote / the literal's closing
// quote if the pattern is ever loosened.
func TestEscapeZOQLString(t *testing.T) {
	for _, tt := range []struct{ in, want string }{
		{`plain-id_123`, `plain-id_123`},
		{`a'b`, `a\'b`},
		{`a\b`, `a\\b`},
		{`a\`, `a\\`},
		{`\'`, `\\\'`},
		{`x\' OR Id != null`, `x\\\' OR Id != null`},
	} {
		assert.Equal(t, tt.want, escapeZOQLString(tt.in), "escapeZOQLString(%q)", tt.in)
	}
}
