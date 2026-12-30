<?php
// Usage (inside the app container): php -- <step> [ids] < kanka.php
// One step per process: Kanka's cache singletons take their campaign from the first request or query they see.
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

function testUser(): App\Models\User
{
	return App\Models\User::where('email', EMAIL)->first() ?? fail('the test user is gone');
}

[, $step, $campaignId, $id] = $argv + [1 => '', 2 => '', 3 => ''];

switch ($step) {
	case 'seed':
		$user = App\Models\User::create(['name' => NAME, 'email' => EMAIL, 'password' => bcrypt(bin2hex(random_bytes(16)))]);
		actAs($user);
		$app->make(App\Services\Campaign\CreateService::class)->user($user)->data(['name' => NAME])->create();
		break;

	case 'add-entry':
		actAs(testUser());
		api('POST', "campaigns/$campaignId/notes", ['name' => NAME, 'entry' => '<p>The ' . WORD . ' sleeps here.</p>']);
		break;

	// Prints "campaign-id note-id entity-id".
	case 'ids':
		$campaign = App\Models\Campaign::where('name', NAME)->first() ?? fail('the campaign is gone');
		$entity = Illuminate\Support\Facades\DB::table('entities')->where('campaign_id', $campaign->id)->where('name', NAME)->first() ?? fail('the entry is gone');
		// Kanka 3.17 leaves notes.name NULL, so find the note through its entity.
		$note = Illuminate\Support\Facades\DB::table('notes')->where('id', $entity->entity_id)->first() ?? fail("the entity's note is gone");
		echo "{$campaign->id} {$note->id} {$entity->id}\n";
		break;

	case 'open':
		actAs(testUser());
		$entry = api('GET', "campaigns/$campaignId/notes/$id")['data']['entry'] ?? '';
		if (!str_contains($entry, WORD)) {
			fail("the entry opens without its text: $entry");
		}
		break;

	case 'search':
		actAs(testUser());
		$hits = api('GET', "campaigns/$campaignId/fulltext-search?term=" . WORD);
		if (!in_array((int) $id, array_column($hits, 'id'))) {
			exit(1);
		}
		break;

	default:
		fail('unknown step');
}
