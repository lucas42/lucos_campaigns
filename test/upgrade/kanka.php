<?php
// Usage (inside the app container): php -- seed|check < kanka.php
// Goes through Kanka's own services and API in-process, as the gate keeps unauthenticated requests out.
require getcwd() . '/vendor/autoload.php';
$app = require getcwd() . '/bootstrap/app.php';
$kernel = $app->make(Illuminate\Contracts\Http\Kernel::class);
$app->instance('request', Illuminate\Http\Request::create(getenv('APP_URL')));
$kernel->bootstrap();

const EMAIL = 'upgrade-test@example.invalid';
const NAME = 'Upgrade test';
// Only in the entry body, so a search hit proves the entry itself was indexed.
const WORD = 'zyzzyva';

function fail(string $message): never
{
	fwrite(STDERR, "FAIL - $message\n");
	exit(1);
}

function api(string $method, string $path, array $body = []): array
{
	global $kernel;
	$request = Illuminate\Http\Request::create(
		getenv('APP_URL') . "/api/1.0/$path",
		$method,
		server: ['CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'application/json'],
		content: $body ? json_encode($body) : null,
	);
	$response = $kernel->handle($request);
	if (!$response->isSuccessful()) {
		fail("$method /api/1.0/$path returned {$response->getStatusCode()}: " . substr((string) $response->getContent(), 0, 2000));
	}
	return json_decode((string) $response->getContent(), true) ?? [];
}

function actAs(App\Models\User $user): void
{
	auth()->setUser($user);
	Laravel\Passport\Passport::actingAs($user);
}

switch ($argv[1] ?? '') {
	case 'seed':
		$user = App\Models\User::create(['name' => NAME, 'email' => EMAIL, 'password' => bcrypt(bin2hex(random_bytes(16)))]);
		actAs($user);
		$campaign = $app->make(App\Services\Campaign\CreateService::class)->user($user)->data(['name' => NAME])->create();
		api('POST', "campaigns/{$campaign->id}/notes", ['name' => NAME, 'entry' => '<p>The ' . WORD . ' sleeps here.</p>']);
		echo "ok   - added a campaign with an entry\n";
		break;

	case 'check':
		$user = App\Models\User::where('email', EMAIL)->first() ?? fail('the test user is gone');
		actAs($user);
		$campaign = App\Models\Campaign::where('name', NAME)->first() ?? fail('the campaign is gone');
		$note = App\Models\Note::where('name', NAME)->first() ?? fail('the entry is gone');

		$entry = api('GET', "campaigns/{$campaign->id}/notes/{$note->id}")['data']['entry'] ?? '';
		if (!str_contains($entry, WORD)) {
			fail("the entry opens without its text: $entry");
		}
		echo "ok   - the entry opens\n";

		// Meilisearch indexes asynchronously, so give it a while.
		for ($attempt = 0; $attempt < 30; $attempt++) {
			$hits = api('GET', "campaigns/{$campaign->id}/fulltext-search?term=" . WORD);
			if (in_array($note->entity->id, array_column($hits, 'id'))) {
				echo "ok   - search finds the entry\n";
				exit(0);
			}
			sleep(2);
		}
		fail('search does not find the entry');

	default:
		fail('usage: seed|check');
}
