# Confirm Internal Link Navigation
This is a simple plugin that injects a confirmation box to any internal document link press before navigating you there. I created it because I was annoyed when I would sometimes inadvertently click an internal link in the Chapter Title or elsewhere that would redirect me to the Table of Contents. Not really a big deal but I didn't want to deal with that anymore.

## How?

The way it works is by inserting a confirmation dialogue between the tap and the navigation actions. It respects your footnote-related settings, so if you have "Show footnotes in popup" enabled, this will still show them in a popup box without any extra steps. It will only fire in the following scenario:

- Link is an internal document link, and
- Link is not a footnote OR "Show footnotes in popup" is disabled (disabled by default in KOReader)

In that case, a confirmation box will appear, asking "Follow this link to another location in the book?", with the options of "Follow link" and cancelling. If you press "Follow link", it will navigate you to the position as it does by default. If you cancel, it will clear the dialogue box and you will remain in the same place in the file.