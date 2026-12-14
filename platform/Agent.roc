import Host
import JsonValue

## A coding agent the platform runs for you: today, a `malachi -mode rpc`
## process. Agents work concurrently: `prompt!` starts a run and returns at
## once, and `wait!`, `wait_any!` and `next_event!` collect what they do.
##
## ```roc
## reviewers = ["security", "performance"]
## 	|> List.map(|focus| {
## 		agent = Agent.spawn!(Agent.config)?
## 		agent.prompt!("Review the uncommitted diff for ${focus} problems.")?
## 		Ok(agent)
## 	})
## ```
Agent :: U64.{

	## How to start an agent. Start from `Agent.config` and change what you
	## need: `{ ..Agent.config, model: "opencode-go/claude-haiku-5-5" }`.
	##
	## - `malachi`: the program to run.
	## - `cwd`: the directory the agent works in.
	## - `model`, `thinking`: passed to malachi; "" keeps its defaults.
	## - `network`: whether the agent's commands may use the network.
	## - `session`: whether malachi saves the session to disk.
	## - `max_turns`, `max_tool_calls`, `max_cost` (USD), `timeout_s`: the
	##   budget for each run (malachi 0.23+). A run that reaches one stops and
	##   answers with what it has, and `next_event!` reports `LimitReached`.
	##   0 keeps the default from malachi's settings ("limits").
	## - `role`: text that opens the agent's system prompt in place of the
	##   coding assistant's (malachi 0.24+); "" keeps it.
	## - `tools`: the built-in tools offered (`read`, `grep`, `glob`, `bash`,
	##   `edit`, `write`, `fetch`, `jobs`, `git`); empty offers them all.
	## - `no_mcp`: start no MCP servers, so only those tools are offered.
	## - `plan_mode`: a read-only workspace, enforced by the sandbox; its
	##   commands can still build and test. With a `role`, malachi tells the
	##   model only that the workspace is read-only.
	Config : {
		malachi : Str,
		cwd : Str,
		model : Str,
		thinking : Str,
		network : Bool,
		session : Bool,
		max_turns : U64,
		max_tool_calls : U64,
		max_cost : F64,
		timeout_s : U64,
		role : Str,
		tools : List(Str),
		no_mcp : Bool,
		plan_mode : Bool,
	}

	## The defaults: `malachi` from the PATH, in the current directory, with
	## malachi's own model, thinking level and run limits, no network, session
	## saved.
	config : Config
	config = {
		malachi: "malachi",
		cwd: ".",
		model: "",
		thinking: "",
		network: False,
		session: True,
		max_turns: 0,
		max_tool_calls: 0,
		max_cost: 0,
		timeout_s: 0,
		role: "",
		tools: [],
		no_mcp: False,
		plan_mode: False,
	}

	## Something an agent did, from `next_event!`.
	Event : [
		RunStarted,
		ToolStarted({ tool : Str, args : Str }),
		ToolEnded({ tool : Str, output : Str, is_error : Bool }),
		Replied(Str),
		LimitReached(Str),
		Answered(Str),
		NoAnswer(Str),
		Settled(Str),
		Failed(Str),
		Exited(Str),
		Other(Str),
	]

	## What a run used: the model, its turns (model calls), tokens, cost in
	## USD (0 when the provider reports none) and how long it took, in ms.
	Usage : { model : Str, turns : U64, tokens : U64, cost : F64, ms : U64 }

	## What the agent's latest run used: all of it once the run settled, so
	## far while it runs.
	usage! : Agent => Usage
	usage! = |Agent.(n)|
		match Host.agent_usage!(n) {
			Ok(u) => u
			Err(_) => { model: "", turns: 0, tokens: 0, cost: 0, ms: 0 }
		}

	## The models malachi can run (`config.malachi`), each a provider and a
	## model id; an agent's `model` is "provider/id". They are the default
	## provider's live list and the built-in models of every other provider
	## with a key. Asked once, in the background: empty until the answer
	## comes, and for a minute after a failed ask.
	models! : {} => List({ provider : Str, id : Str })
	models! = |{}| Host.agent_models!(config.malachi)

	## Start an agent with this configuration.
	spawn! : Config => Try(Agent, [SpawnFailed(Str)])
	spawn! = |cfg|
		match Host.agent_spawn!(cfg) {
			Ok(n) => Ok(Agent.(n))
			Err(msg) => Err(SpawnFailed(msg))
		}

	## Start a run with this message and return without waiting for it.
	## Fails if the agent is already running or refused the prompt.
	prompt! : Agent, Str => Try({}, [PromptFailed(Str)])
	prompt! = |Agent.(n), message|
		match Host.agent_prompt!(n, message, "") {
			Ok({}) => Ok({})
			Err(msg) => Err(PromptFailed(msg))
		}

	## How to ask a run for its result as data (malachi 0.24+): a JSON
	## Schema for an object, as JSON text, and what the answer tool is for.
	## The agent answers by calling a tool, which malachi checks against the
	## schema, reminding an agent that stops without answering.
	AnswerSpec : { schema : Str, description : Str }

	## Like `prompt!`, asking the run for an answer that fits `spec`; read it
	## with `answer!` once the run has settled.
	prompt_for! : Agent, Str, AnswerSpec => Try({}, [PromptFailed(Str)])
	prompt_for! = |Agent.(n), message, spec| {
		answer = "{\"schema\": ${spec.schema}, \"description\": ${quote(spec.description)}}"
		match Host.agent_prompt!(n, message, answer) {
			Ok({}) => Ok({})
			Err(msg) => Err(PromptFailed(msg))
		}
	}

	## The answer the latest run gave, or why it gave none (it asked for
	## none, a limit stopped it, it would not answer).
	answer! : Agent => Try(JsonValue, [NoAnswer(Str)])
	answer! = |Agent.(n)|
		match Host.agent_answer!(n) {
			Ok(text) =>
				match JsonValue.parse(text) {
					Ok(v) => Ok(v)
					Err(BadJson(msg)) => Err(NoAnswer("malachi sent an answer that is not JSON: ${msg}"))
				}
			Err(why) => Err(NoAnswer(why))
		}

	## Prompt for an answer and wait: the run's final reply, and its answer.
	ask_for! : Agent, Str, AnswerSpec => Try({ reply : Str, answer : Try(JsonValue, [NoAnswer(Str)]) }, [PromptFailed(Str), RunFailed(Str)])
	ask_for! = |agent, message, spec| {
		agent.prompt_for!(message, spec)?
		reply = agent.wait!()?
		Ok({ reply, answer: agent.answer!() })
	}

	## `s` as a JSON string.
	quote : Str -> Str
	quote = |s| {
		escaped = s.replace_each("\\", "\\\\").replace_each("\"", "\\\"").replace_each("\n", "\\n").replace_each("\t", "\\t").replace_each("\r", "\\r")
		"\"${escaped}\""
	}

	## Wait for the current run to settle and return the final reply.
	wait! : Agent => Try(Str, [RunFailed(Str)])
	wait! = |Agent.(n)|
		match Host.agent_wait!(n, 0) {
			Settled(text) => Ok(text)
			Failed(msg) => Err(RunFailed(msg))
			TimedOut => Err(RunFailed("timed out"))
		}

	## Like `wait!`, giving up after `timeout_ms` milliseconds.
	wait_for! : Agent, U64 => Try(Str, [RunFailed(Str), TimedOut])
	wait_for! = |Agent.(n), timeout_ms|
		match Host.agent_wait!(n, timeout_ms) {
			Settled(text) => Ok(text)
			Failed(msg) => Err(RunFailed(msg))
			TimedOut => Err(TimedOut)
		}

	## Prompt and wait for the reply.
	ask! : Agent, Str => Try(Str, [PromptFailed(Str), RunFailed(Str)])
	ask! = |agent, message| {
		agent.prompt!(message)?
		agent.wait!()
	}

	## The first of these agents to finish its run, with its result. Take it
	## out of the list before asking again. `timeout_ms` 0 waits as long as it
	## takes.
	wait_any! : List(Agent), U64 => [Finished(Agent, Try(Str, [RunFailed(Str)])), TimedOut]
	wait_any! = |agents, timeout_ms|
		match Host.agent_wait_any!(ids(agents), timeout_ms) {
			Finished(r) =>
				if r.failed {
					Finished(Agent.(r.agent), Err(RunFailed(r.text)))
				} else {
					Finished(Agent.(r.agent), Ok(r.text))
				}
			TimedOut => TimedOut
		}

	## Wait for every agent's run, and return the results in list order.
	## The agents run concurrently, so this takes as long as the slowest.
	wait_all! : List(Agent) => List(Try(Str, [RunFailed(Str)]))
	wait_all! = |agents| {
		var $results = []
		for agent in agents {
			$results = $results.append(agent.wait!())
		}
		$results
	}

	## The next event from any of these agents, waiting up to `timeout_ms`
	## milliseconds (0: as long as it takes).
	next_event! : List(Agent), U64 => [Event(Agent, Event), TimedOut]
	next_event! = |agents, timeout_ms|
		match Host.agent_next_event!(ids(agents), timeout_ms) {
			Event(e) => Event(Agent.(e.agent), to_event(e))
			TimedOut => TimedOut
		}

	## Redirect a run in progress: the message reaches the agent before its
	## next model call.
	steer! : Agent, Str => Try({}, [SteerFailed(Str)])
	steer! = |Agent.(n), message|
		match Host.agent_steer!(n, message) {
			Ok({}) => Ok({})
			Err(msg) => Err(SteerFailed(msg))
		}

	## Stop a run in progress. The run fails with "aborted"; the agent stays
	## up for the next prompt.
	abort! : Agent => Try({}, [AbortFailed(Str)])
	abort! = |Agent.(n)|
		match Host.agent_abort!(n) {
			Ok({}) => Ok({})
			Err(msg) => Err(AbortFailed(msg))
		}

	## Stop the agent's process.
	close! : Agent => {}
	close! = |Agent.(n)| Host.agent_close!(n)

	## The agent's number, unique within this program.
	id : Agent -> U64
	id = |Agent.(n)| n

	ids : List(Agent) -> List(U64)
	ids = |agents| agents.map(|Agent.(n)| n)

	to_event : { agent : U64, kind : Str, name : Str, detail : Str, is_error : Bool } -> Event
	to_event = |e|
		match e.kind {
			"run_start" => RunStarted
			"tool_start" => ToolStarted({ tool: e.name, args: e.detail })
			"tool_end" => ToolEnded({ tool: e.name, output: e.detail, is_error: e.is_error })
			"reply" => Replied(e.detail)
			"limit" => LimitReached(e.detail)
			"answer" => if e.is_error NoAnswer(e.detail) else Answered(e.detail)
			"settled" => Settled(e.detail)
			"failed" => Failed(e.detail)
			"exited" => Exited(e.detail)
			_ => Other(e.kind)
		}
}
