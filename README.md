# koeader-readestbookprogress
Patches KOReader to use the same book/page progress calculation as Readest. *Built with AI assistance*

Feel free to fork or make any PRs. I will probably not be actively maintaining this but I should be replying to any PRs or issues. This is relatively small-scope so it may be a single-release patch.

## Why?
I created this for the express purpose of making sure my external progress syncs (e.g., the BookOrbit plugin and its function to push to Hardcover, Storygraph, etc.) used the same way to calculate % complete in KOReader and in Readest.

By default, certain book files may have a few percentage points difference between KOReader and Readest at the same point in the book, which can cause backwards progress syncs. For example, you may read a book in KOReader to 68%, and then open the same book, opened to the same page in Readest, and read one chapter, but actually end up at 67% due to the different calculations.

## What is the actual difference?
KOReader calculates just by rendered pages. So if it has 1,000 pages calculated as the book size, and you are on page 567, you are at 56.7%.

Readest calculates by the amount of book space reached, which is weighted towards actual content. So if you are reading a chapter that contains a lot of white space, you will progress slower than in KOReader, which just takes the straight # of pages. It is not exactly but is similar to what % of the book's file size you have progressed through. The formula is:

**_Progress % = (Bytes before current section + (Current section bytes * % of way through current section)) / Total content bytes_**

## What is changed?
This patch replaces **_ReaderRolling:getLastPercent()_** and **_ReaderFooter:getBookProgress()_**. **_ReaderRolling:getLastPercent()_** is the main function that returns the default percentage, and this patch is replacing it with the Readest calculation. **_ReaderFooter:getBookProgress()_** is what the footer shows when looking at the status bar, and we just feed the prior value into this one.

## Compatibility
I aimed for this primarily to work with the BookOrbit plugin, which pushes to Hardcover and Storygraph after it receives my progress sync. Any plugin that grabs **_rolling:getLastPercent_** will utilize this new calculation. Any that calculate the percentage themselves (such as HardcoverSync and ShelfSync), through a method like raw_page / document_pages, will not be impacted by this. I wanted to keep it low impact, since this works for my use case and it was going to get messy if I tried patching plugins just to get it to work with this patch. 
